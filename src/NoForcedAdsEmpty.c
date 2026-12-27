// Diagnostic only: an injected dylib that does nothing at all.
// If the game still fails to launch with this, the problem is the
// injection route / target app, not the NoForcedAds code.
__attribute__((constructor))
static void NoForcedAdsEmptyInit(void) {
}
