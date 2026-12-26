#import <Foundation/Foundation.h>

// Software display connection (disconnect / reconnect) for the ddc-bridge helper.
// Verbs: status | disconnect | reconnect | reconnect-all. See docs/display-disconnect-plan.md.

typedef struct {
    BOOL dryRun;              // never call the private API; never write the hint
    const char *snapshotPath; // test only: read displays and boot id from a JSON file (implies dryRun for changes)
    const char *stateDir;     // test only: directory of the hint and lock files
} DisplayOptions;

extern DisplayOptions gDisplayOptions;

BOOL isDisplayVerb(const char *verb);
int runDisplayVerb(const char *verb, int count, const char **args, NSArray *profiles);
// For `info`: the monitors in the online list, and the one that is soft-disconnected (or nil), also while another one is online.
NSArray *onlineMonitors(NSArray *profiles);
NSDictionary *disconnectedMonitor(NSArray *profiles);

// Shared with HDMILink.m: the same display list (live or --snapshot), state directory, flock and watchdog.
NSArray *displaysLive(void);
NSArray *displaysSnapshot(NSString **bootID);
NSArray *displaysRemaining(NSArray *displays, NSDictionary *target); // real lit screens; a BMD capture input never counts
NSString *displayStateDirectory(void);
BOOL displayAcquireLock(void);
void displayStartWatchdog(int deadline);
BOOL displayWaitUntil(BOOL (^done)(NSArray *), double seconds);
