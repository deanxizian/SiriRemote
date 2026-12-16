// Compile the actual owner expiration and revocation functions in isolation.
// No XPC listener, production PCM mapping, signal target or system defaults.
#define main capture_daemon_entrypoint
#include "srm_captured.c"
#undef main
#include <assert.h>

static void check_deadlines(void)
{
    SRMClientLease lease = {11, 90, 100};
    assert(srm_client_remaining(lease, 100, 1000) == 1500);
    assert(!srm_client_renew(&lease, 0, 11, 200, 210, 1000));
    assert(!srm_client_renew(&lease, 1, 12, 200, 210, 1000));
    assert(!srm_client_renew(&lease, 1, 11, 220, 210, 1000));
    assert(!srm_client_renew(&lease, 1, 11, 99, 210, 1000));
    assert(lease.issued == 100);
    assert(srm_client_renew(&lease, 1, 11, 500, 510, 1000));
    assert(srm_client_remaining(lease, 1999, 1000) == 1);
    assert(!srm_client_remaining(lease, 2000, 1000));
    assert(!srm_client_renew(&lease, 1, 11, 1999, 2000, 1000));
    assert(!srm_client_remaining((SRMClientLease){11, 0, 100}, 110, 1000));
}

static void check_revocation(void)
{
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    g_ticks_per_second = NSEC_PER_SEC * (uint64_t)tb.denom / tb.numer;
    g_audio = calloc(1, sizeof(*g_audio));
    assert(g_audio);
    g_clock = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_resume(g_clock);
    // An opaque retained owner stands in for an open, unresponsive XPC peer.
    g_owner = (xpc_connection_t)xpc_dictionary_create(NULL, NULL, 0);
    g_lease = (SRMClientLease){7, 57, mach_continuous_time()};
    g_phase = PipelineCapturing;
    uint64_t first = srm_audio_begin(g_audio);
    atomic_store(&g_audio->producerActive, first);
    assert(check_owner_lease(1) && srm_audio_active(g_audio));
    assert(atomic_load(&g_audio->leaseExpiresAt) > mach_absolute_time());
    g_lease.issued = mach_continuous_time() - 2 * g_ticks_per_second;
    assert(!check_owner_lease(1));
    assert(!g_owner && g_phase == PipelineStopping && !g_lease.service);
    assert(!srm_audio_active(g_audio) && atomic_load(&g_audio->leaseExpiresAt) == 0);
    assert(atomic_load(&g_audio->generation) != first);
    assert(!srm_client_renew(&g_lease, 1, 7, 10, 12, 1000));
    // Simulate the next accepted hold after reaping, without touching a child.
    g_owner = (xpc_connection_t)xpc_dictionary_create(NULL, NULL, 0);
    g_phase = PipelineCapturing;
    g_lease = (SRMClientLease){8, 57, mach_continuous_time()};
    uint64_t next = srm_audio_begin(g_audio);
    atomic_store(&g_audio->producerActive, next);
    assert(next != first && check_owner_lease(1) && srm_audio_active(g_audio));
    drop_owner();
    dispatch_source_cancel(g_clock);
    dispatch_release(g_clock);
    free(g_audio);
}

static void check_logging_policy(void)
{
    CFMutableDictionaryRef before = CFDictionaryCreateMutable(NULL, 0,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    assert(should_disable_file_traces(NULL, 1));
    assert(!should_disable_file_traces(NULL, 0));
    assert(should_disable_file_traces(before, 0));
    CFDictionarySetValue(before, CFSTR("HCIFileTraces"), kCFBooleanTrue);
    assert(!should_disable_file_traces(before, 0));
    CFDictionarySetValue(before, CFSTR("HCIFileTraces"), kCFBooleanFalse);
    assert(should_disable_file_traces(before, 0));
    int zero = 0;
    CFNumberRef number = CFNumberCreate(NULL, kCFNumberIntType, &zero);
    CFDictionarySetValue(before, CFSTR("HCIFileTraces"), number);
    assert(should_disable_file_traces(before, 0));
    CFRelease(number);
    CFRelease(before);
}

int main(void)
{
    check_deadlines();
    check_revocation();
    check_logging_policy();
    puts("PASS owner heartbeat, late peer, expired lease, new hold, system logging policy");
    return 0;
}
