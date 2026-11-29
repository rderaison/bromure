// What the About box shows: the app's version (package.json) and, in a CI
// build, the Jenkins build that made it (BUILD_NUMBER; BROMURE_BUILD_ID wins
// when set). Baked into the preload by esbuild: a packaged app has no
// npm_package_version or build environment at run time.
export function buildDefines(version, env) {
  const raw = env.BROMURE_BUILD_ID ?? env.BUILD_NUMBER ?? '';
  // Only a plain identifier ends up in the UI.
  const buildID = /^[A-Za-z0-9._-]{1,40}$/.test(raw) ? raw : '';
  return {
    __BROMURE_VERSION__: JSON.stringify(String(version)),
    __BROMURE_BUILD_ID__: JSON.stringify(buildID),
  };
}
