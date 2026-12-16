#ifndef SRM_CLIENT_LEASE_H
#define SRM_CLIENT_LEASE_H

#include <stdint.h>

// Issued on the App's main thread, in mach_continuous_time ticks. A sleep,
// a hung UI or delayed XPC delivery cannot make an old heartbeat fresh.
typedef struct {
    uint64_t session, service, issued;
} SRMClientLease;

static inline uint64_t srm_client_remaining(SRMClientLease lease, uint64_t now, uint64_t hz)
{
    const uint64_t timeout = hz + hz / 2;
    if (!lease.session || !lease.service || !lease.issued || lease.issued > now ||
        now - lease.issued >= timeout) return 0;
    return timeout - (now - lease.issued);
}

static inline int srm_client_renew(SRMClientLease *lease, int same_peer, uint64_t session,
                                   uint64_t issued, uint64_t now, uint64_t hz)
{
    if (!same_peer || session != lease->session || issued <= lease->issued ||
        issued > now || !srm_client_remaining(*lease, now, hz)) return 0;
    lease->issued = issued;
    return 1;
}

#endif
