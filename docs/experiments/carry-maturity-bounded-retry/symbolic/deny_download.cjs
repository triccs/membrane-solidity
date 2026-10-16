// Guard the pinned Quint download path (apalache.js uses global fetch).
// Local gRPC uses its separate HTTP/2 client; no fetch request is permitted.
globalThis.fetch = async function () {
  throw new Error('Symbolic preparation forbids fetch/download fallback');
};
