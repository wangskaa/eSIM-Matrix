import { toUpdateFeedEntry } from "../../../tools/update_feed_entry.ts";

import type { Env } from './types.ts';

export default {
    async fetch(request: Request, env: Env, ctx: any): Promise<Response> {
        if (request.method !== 'GET') {
            return new Response('Method not allowed. Use GET.', { status: 405 });
        }

        const url = new URL(request.url);

        // 1. Basic Caching Logic
        const cache = (caches as any).default;
        // Separate this representation from cached responses that replaced artifact URLs.
        // Use a clean GET request so conditional/Range headers do not poison cache lookups.
        const cacheKey = new Request(`${url.origin}${url.pathname}?feed-schema=2`, {
            method: 'GET',
        });

        const countryHeader = (request as any).cf?.country || 'Unknown';
        let response = await cache.match(cacheKey);
        if (response) {
            const hitHeaders = new Headers(response.headers);
            hitHeaders.set('X-Config-Cache', 'HIT');
            hitHeaders.set('X-Visitor-Country', countryHeader);
            return new Response(response.body, { status: response.status, headers: hitHeaders });
        }

        try {
            // Extract app name from path
            let appName = url.pathname.split('/')[1];
            if (!appName || appName === '') {
                appName = env.DEFAULT_COLLECTION || 'app_updates';
            }

            if (appName.endsWith('.json')) {
                appName = appName.substring(0, appName.length - 5);
            }

            const config: Record<string, Record<string, unknown>> = Object.create(null);

            // Retrieve all builds from D1
            const stmt = env.DB.prepare('SELECT platform, identifier, version, build, url, data FROM app_updates WHERE app_name = ?');
            const { results } = await stmt.bind(appName).all();

            const builds = results || [];

            for (const build of builds) {
                const platform = build.platform as string;
                const identifier = build.identifier as string;
                if (
                    !platform ||
                    !identifier ||
                    platform === '__proto__' ||
                    platform === 'constructor' ||
                    platform === 'prototype' ||
                    identifier === '__proto__' ||
                    identifier === 'constructor' ||
                    identifier === 'prototype'
                ) {
                    continue;
                }
                let data: unknown;
                try {
                    data = toUpdateFeedEntry({
                        version: build.version as string,
                        build: build.build as number,
                        url: build.url as string | null,
                        data: build.data as string,
                    });
                } catch (_) {
                    continue;
                }

                if (!Object.prototype.hasOwnProperty.call(config, platform)) {
                    config[platform] = Object.create(null);
                }
                config[platform][identifier] = data;
            }

            let responseBody = JSON.stringify(config, null, 4);

            const cachedResponse = new Response(responseBody, {
                headers: {
                    'Content-Type': 'application/json',
                    'Access-Control-Allow-Origin': '*',
                    'X-Config-Cache': 'MISS',
                    // Cache on Cloudflare's edge for 5 minutes
                    'Cache-Control': 'public, s-maxage=300'
                },
            });

            // Store shared response in cache without visitor-specific headers.
            ctx.waitUntil(cache.put(cacheKey, cachedResponse.clone()).catch(() => {}));

            const outHeaders = new Headers(cachedResponse.headers);
            outHeaders.set('X-Visitor-Country', countryHeader);
            return new Response(cachedResponse.body, { headers: outHeaders });
        } catch (_) {
            return new Response(JSON.stringify({ error: 'internal_error' }), {
                status: 500,
                headers: { 'Content-Type': 'application/json' },
            });
        }
    },
};
