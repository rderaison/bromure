// Cloudflare Worker fronting https://dl.bromure.io → DigitalOcean Spaces.
//
// Deployed manually (dashboard or `wrangler deploy`) — this copy is the
// versioned source of truth; keep it in sync with what's live.
//
// Cache policy mirrors tools/spaces-put.mjs's per-object Cache-Control:
//
//   apt/     — the APT repository (tools/apt-publish.mjs,
//              linux/packaging/APT.md). Its indexes (dists/<suite>/
//              InRelease, Release, Release.gpg, main/binary-*/Packages,
//              Packages.gz) are rewritten in place on every publish: 1s,
//              from the plain origin, like the manifests below. A stale
//              InRelease holds every server on the old version (apt reads
//              Packages through InRelease's hashes) and fails the release
//              pipeline's read-back. Immutable, cached like any artifact:
//              pool/ (one file per version) and dists/…/by-hash/ (named by
//              their SHA-256). The keyring changes only on a key rotation:
//              5 minutes.
//
//   *.json   — 1s. Mutable manifests republished in place
//              (images/img-catalog.json, mlx/catalog.json) that drive
//              install/update decisions. The image publish pipeline
//              (scripts/publish-image.sh) polls the edge for propagation
//              before deleting the previous image, so a long edge TTL
//              here directly stalls (or fails) the weekly publish.
//              These are also fetched from the plain Spaces origin, NOT
//              DO's CDN endpoint, so there's no second cache layer that
//              could serve a stale manifest after Cloudflare refreshes.
//
//   *.html   — 60s. Mutable pointer files (the pip find-links page).
//
//   *.m3u8   — 60s, from the plain origin. HLS playlists under media/ are
//              republished in place when a video is re-cut, so they cannot
//              sit at the edge for a day the way the segments they point at
//              can. Same reasoning as the manifests above; shorter TTL is
//              cheap because a playlist is a few KB.
//
//   the rest — 24h, via DO's CDN endpoint. Binary artifacts are
//              immutable per filename (base.img.gz lives under a
//              per-build uuid prefix; wheels/DMGs are versioned; HLS
//              segments get new names on every re-cut), so
//              double-caching is safe and shields the origin. Note
//              Cloudflare won't cache objects past its plan's size limit
//              (e.g. 512 MB) — the multi-GB image streams through and is
//              effectively served by DO's CDN, which is exactly why the
//              immutable route keeps the CDN hostname.
//
//   errors   — 404s for 1s (an upload that fixes one must be visible
//              immediately), 5xx never.
//
// CORS: the website's video player (hls.js) fetches playlists and segments
// under media/ with fetch() from https://bromure.io, so those responses need
// an Access-Control-Allow-Origin. Safari plays HLS natively and never asks
// for it, which is why a missing header looks fine on a Mac and breaks
// Chrome and Firefox. Nothing else served here is read cross-origin, so the
// header is only added for requests that carry an Origin we recognise.

const SPACES_ORIGIN = "bromure-dl.nyc3.digitaloceanspaces.com";     // no DO CDN
const SPACES_CDN = "bromure-dl.nyc3.cdn.digitaloceanspaces.com";    // DO CDN

const CORS_ORIGINS = new Set([
  "https://bromure.io",
  "https://www.bromure.io",
]);

function policyFor(pathname) {
  // Before the extension rules: apt/ has none of those, and its indexes
  // would otherwise fall to "the rest" (24h, DO's CDN in front too).
  if (pathname.startsWith("/apt/")) {
    if (pathname.startsWith("/apt/pool/") || pathname.includes("/by-hash/")) {
      return { hostname: SPACES_CDN, ttl: 86400 };
    }
    if (pathname.startsWith("/apt/bromure-archive-keyring.")) {
      return { hostname: SPACES_ORIGIN, ttl: 300 };
    }
    return { hostname: SPACES_ORIGIN, ttl: 1 };
  }
  if (pathname.endsWith(".json")) {
    return { hostname: SPACES_ORIGIN, ttl: 1 };
  }
  if (pathname.endsWith(".html")) {
    return { hostname: SPACES_ORIGIN, ttl: 60 };
  }
  if (pathname.endsWith(".m3u8")) {
    return { hostname: SPACES_ORIGIN, ttl: 60 };
  }
  return { hostname: SPACES_CDN, ttl: 86400 };
}

/**
 * Echo back the caller's origin when we allow it.
 *
 * This runs on the response the Worker is about to return, never on the one
 * that goes into the cache: Cloudflare only honours `Vary: Accept-Encoding`,
 * so a cached object carrying `Access-Control-Allow-Origin: …bromure.io`
 * could otherwise be served to www.bromure.io and fail. Adding the header
 * per request, after the cache lookup, keeps the cached copy origin-free.
 */
function withCors(response, request) {
  const origin = request.headers.get("Origin");
  if (!origin || !CORS_ORIGINS.has(origin)) return response;

  const out = new Response(response.body, response);
  out.headers.set("Access-Control-Allow-Origin", origin);
  out.headers.append("Vary", "Origin");
  // Range responses need these readable for a player to seek.
  out.headers.set("Access-Control-Expose-Headers", "Content-Length, Content-Range");
  return out;
}

export default {
  async fetch(request) {
    const url = new URL(request.url);

    // A simple GET with a Range header is CORS-safelisted and never
    // preflights, but answer OPTIONS anyway so a future player that sends
    // one does not get the origin's 403.
    if (request.method === "OPTIONS" && request.headers.get("Origin")) {
      return withCors(
        new Response(null, {
          status: 204,
          headers: {
            "Access-Control-Allow-Methods": "GET, HEAD, OPTIONS",
            "Access-Control-Allow-Headers": "Range",
            "Access-Control-Max-Age": "3600",
          },
        }),
        request
      );
    }

    const policy = policyFor(url.pathname);
    url.hostname = policy.hostname;

    const newReq = new Request(url.toString(), request);
    newReq.headers.set("Host", policy.hostname);

    const response = await fetch(newReq, {
      cf: {
        cacheEverything: true,
        cacheTtlByStatus: {
          "200-299": policy.ttl,
          "404": 1,
          "500-599": 0,
        },
      },
    });

    return withCors(response, request);
  },
};
