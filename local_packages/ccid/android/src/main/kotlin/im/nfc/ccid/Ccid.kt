package im.nfc.ccid

import android.hardware.usb.UsbDeviceConnection
import android.hardware.usb.UsbEndpoint
import android.hardware.usb.UsbInterface

class Ccid(
    private val usbDeviceConnection: UsbDeviceConnection,
    private val bulkIn: UsbEndpoint,
    private val bulkOut: UsbEndpoint,
    private val usbInterface: UsbInterface? = null
) {
    private var currentSeq = 0.toByte()

    /**
     * Releases the claimed interface and closes the USB connection.
     *
     * Safe when the interface was never claimed and safe to call twice:
     * both platform calls are no-ops in those cases.
     */
    fun close() {
        try {
            if (usbInterface != null) {
                usbDeviceConnection.releaseInterface(usbInterface)
            }
        } finally {
            usbDeviceConnection.close()
        }
    }

    fun iccPowerOn(voltage: Byte = 0): ByteArray {
        val seq = currentSeq++
        val command = byteArrayOf(
            MESSAGE_TYPE_PC_TO_RDR_ICCPOWERON,
            0x00, 0x00, 0x00, 0x00,
            0x00,
            seq,
            voltage, // Auto voltage selection
            0x00, 0x00
        )
        sendCcidPcToRdrMessage(command)
        val response = receiveCcidRdrToPcMessage(seq)
        return response.data
    }

    fun iccPowerOff() {
        val seq = currentSeq++
        val command = byteArrayOf(
            MESSAGE_TYPE_PC_TO_RDR_ICCPOWEROFF,
            0x00, 0x00, 0x00, 0x00,
            0x00,
            seq,
            0x00, 0x00, 0x00
        )
        sendCcidPcToRdrMessage(command)
        // USB CCID 1.1 (§6.1.2/§6.2.2): PC_to_RDR_IccPowerOff always produces an
        // RDR_to_PC_SlotStatus (0x81) reply. Consume it so subsequent commands do
        // not read a stale header and desynchronize the sequence counter.
        receiveCcidRdrToPcMessage(
            expectedSeq = seq,
            expectedType = MESSAGE_TYPE_RDR_TO_PC_SLOTSTATUS,
            requireActiveIcc = false,
        )
    }

    fun xfrBlock(apdu: ByteArray): ByteArray {
        val seq = currentSeq++
        val command = byteArrayOf(
            MESSAGE_TYPE_PC_TO_RDR_XFRBLOCK,
            apdu.size.toByte(),
            (apdu.size shr 8).toByte(),
            (apdu.size shr 16).toByte(),
            (apdu.size shr 24).toByte(),
            0x00,
            seq,
            0x00,
            0x00,
            0x00
        )
        val data = command + apdu

        val maxPacket = bulkOut.maxPacketSize
        if (maxPacket <= 0) {
            throw CcidException("Invalid bulkOut maxPacketSize: $maxPacket")
        }
        var bytesSent = 0
        while (bytesSent < data.size) {
            val chunkSize = minOf(data.size - bytesSent, maxPacket)
            val chunk = data.copyOfRange(bytesSent, bytesSent + chunkSize)
            sendCcidPcToRdrMessage(chunk)
            bytesSent += chunkSize
        }

        return receiveCcidRdrToPcMessage(seq).data
    }


    fun getDescriptor(interfaceIdx: Int): CcidDescriptor? {
        val rawDescriptors = usbDeviceConnection.rawDescriptors ?: return null
        var byteIndex = 0
        var currInterfaceNumber = 0

        while (byteIndex + 2 <= rawDescriptors.size) {
            val descriptorLength = rawDescriptors[byteIndex].toInt() and 0xff
            if (descriptorLength < 2 || byteIndex + descriptorLength > rawDescriptors.size) {
                break
            }
            val descriptorType = rawDescriptors[byteIndex + 1].toInt() and 0xff

            // Check if it's an interface descriptor
            if (descriptorType == 0x04 && descriptorLength >= 3) {
                currInterfaceNumber = rawDescriptors[byteIndex + 2].toInt() and 0xff
            }
            // Check if it's a CCID class descriptor and the interface number matches
            else if (descriptorType == 0x21 && descriptorLength >= 44 && currInterfaceNumber == interfaceIdx) {
                val dwProtocols = (rawDescriptors[byteIndex + 6].toInt() and 0xff) or
                        ((rawDescriptors[byteIndex + 7].toInt() and 0xff) shl 8) or
                        ((rawDescriptors[byteIndex + 8].toInt() and 0xff) shl 16) or
                        ((rawDescriptors[byteIndex + 9].toInt() and 0xff) shl 24)
                val dwFeatures = (rawDescriptors[byteIndex + 40].toInt() and 0xff) or
                        ((rawDescriptors[byteIndex + 41].toInt() and 0xff) shl 8) or
                        ((rawDescriptors[byteIndex + 42].toInt() and 0xff) shl 16) or
                        ((rawDescriptors[byteIndex + 43].toInt() and 0xff) shl 24)
                val dwMaxIFSD = (rawDescriptors[byteIndex + 28].toInt() and 0xff) or
                        ((rawDescriptors[byteIndex + 29].toInt() and 0xff) shl 8) or
                        ((rawDescriptors[byteIndex + 30].toInt() and 0xff) shl 16) or
                        ((rawDescriptors[byteIndex + 31].toInt() and 0xff) shl 24)
                val levelOfExchange = when ((dwFeatures shr 16) and 0xFF) {
                    0x01 -> LevelOfExchange.TPDU
                    0x02 -> LevelOfExchange.ShortAPDU
                    0x04 -> LevelOfExchange.ExtendedAPDU
                    else -> throw CcidException("Unknown level of exchange")
                }
                return CcidDescriptor(dwProtocols.toByte(), levelOfExchange, dwMaxIFSD)
            }

            byteIndex += descriptorLength
        }

        return null
    }

    private fun sendCcidPcToRdrMessage(message: ByteArray) {
        val transmitted = usbDeviceConnection.bulkTransfer(bulkOut, message, message.size, 1000)
        if (transmitted != message.size) {
            throw CcidException("Failed to transmit data ($transmitted / ${message.size})")
        }
    }

    private fun receiveCcidRdrToPcMessage(
        expectedSeq: Byte,
        expectedType: Byte = MESSAGE_TYPE_RDR_TO_PC_DATABLOCK,
        requireActiveIcc: Boolean = true,
    ): CcidRdrToPcMessage {
        var message: CcidRdrToPcMessage
        var wtxCount = 0
        do {
            message = receiveRawMessage(expectedSeq, expectedType)
            if (message.isStatusTimeoutExtensionRequest && ++wtxCount > MAX_WTX_COUNT) {
                throw CcidException("CCID timeout extension limit exceeded")
            }
        } while (message.isStatusTimeoutExtensionRequest)

        if (requireActiveIcc) {
            if (!message.isStatusSuccess) {
                if (message.iccStatus == 2) {
                    throw CcidCardNotFoundException("Card error: ${message.iccStatus}")
                }
                throw CcidException("Card error: ${message.iccStatus}")
            }
        } else if (message.commandStatus != 0x00) {
            throw CcidException("Card power-off error: commandStatus=${message.commandStatus}, iccStatus=${message.iccStatus}")
        }

        return message
    }

    private fun receiveRawMessage(
        expectedSeq: Byte,
        expectedType: Byte = MESSAGE_TYPE_RDR_TO_PC_DATABLOCK,
    ): CcidRdrToPcMessage {
        var retries = 3
        var bytesRead: Int
        val buffer = ByteArray(maxOf(bulkIn.maxPacketSize, HEADER_SIZE))
        do {
            bytesRead = usbDeviceConnection.bulkTransfer(bulkIn, buffer, buffer.size, USB_TIMEOUT)
        } while (bytesRead <= 0 && retries-- > 0)

        if (bytesRead < HEADER_SIZE) {
            throw CcidException("Incorrect header")
        }
        if (buffer[0] != expectedType) {
            throw CcidException("Unexpected message type")
        }
        val message = CcidRdrToPcMessage.parseHeader(buffer)
        if (message.seq != expectedSeq) {
            throw CcidException("Unexpected sequence number ${message.seq}, expected $expectedSeq")
        }
        if (message.length < 0 || message.length > MAX_MESSAGE_BYTES) {
            throw CcidException("Invalid CCID payload length: ${message.length}")
        }

        val dataBuffer = ByteArray(message.length)
        // A reader may pad its bulk reply to the endpoint packet size, so the
        // number of bytes the host reads can exceed the Lc declared in the
        // header. Copying that straight into a message.length buffer threw
        // ArrayIndexOutOfBoundsException on short responses such as 90 00.
        var bytesBuffered = minOf(bytesRead - HEADER_SIZE, message.length)
        if (bytesBuffered > 0) {
            System.arraycopy(buffer, HEADER_SIZE, dataBuffer, 0, bytesBuffered)
        }

        while (bytesBuffered < message.length) {
            bytesRead = usbDeviceConnection.bulkTransfer(bulkIn, buffer, buffer.size, USB_TIMEOUT)
            if (bytesRead <= 0) {
                throw CcidException("Failed to read data")
            }
            val toCopy = minOf(bytesRead, message.length - bytesBuffered)
            System.arraycopy(buffer, 0, dataBuffer, bytesBuffered, toCopy)
            bytesBuffered += toCopy
        }

        return message.withData(dataBuffer)
    }

    companion object {
        private const val HEADER_SIZE = 10
        private const val USB_TIMEOUT = 5000
        private const val MAX_MESSAGE_BYTES = 262_144
        private const val MAX_WTX_COUNT = 60

        private const val MESSAGE_TYPE_PC_TO_RDR_ICCPOWERON = 0x62.toByte()
        private const val MESSAGE_TYPE_PC_TO_RDR_ICCPOWEROFF = 0x63.toByte()
        private const val MESSAGE_TYPE_PC_TO_RDR_XFRBLOCK = 0x6F.toByte()
        private const val MESSAGE_TYPE_RDR_TO_PC_DATABLOCK = 0x80.toByte()
        private const val MESSAGE_TYPE_RDR_TO_PC_SLOTSTATUS = 0x81.toByte()
    }
}

class CcidException(message: String) : Exception(message)
class CcidCardNotFoundException(message: String) : Exception(message)

data class CcidRdrToPcMessage(
    val messageType: Byte,
    val length: Int,
    val slot: Byte,
    val seq: Byte,
    val status: Byte,
    val error: Byte,
    val specific: Byte,
    val data: ByteArray
) {
    fun withData(data: ByteArray): CcidRdrToPcMessage {
        return CcidRdrToPcMessage(
            messageType,
            length,
            slot,
            seq,
            status,
            error,
            specific,
            data
        )
    }

    val iccStatus: Int
        get() = status.toInt() and 0x03

    val commandStatus: Int
        get() = (status.toInt() shr 6) and 0x03

    val isStatusTimeoutExtensionRequest: Boolean
        get() = commandStatus == 0x02

    val isStatusSuccess: Boolean
        get() = commandStatus == 0x00 && iccStatus == 0x00

    companion object {
        fun parseHeader(data: ByteArray): CcidRdrToPcMessage {
            return CcidRdrToPcMessage(
                data[0],
                (data[1].toInt() and 0xff) or ((data[2].toInt() and 0xff) shl 8) or ((data[3].toInt() and 0xff) shl 16) or ((data[4].toInt() and 0xff) shl 24),
                data[5],
                data[6],
                data[7],
                data[8],
                data[9],
                byteArrayOf()
            )
        }
    }
}
