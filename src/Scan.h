#import <Foundation/Foundation.h>
#include <stdatomic.h>
#include <stdint.h>
extern _Atomic(bool) stopScan;
extern _Atomic(uint64_t) seenItems;
NSString *storePath(void);
NSString *reportPath(void);
NSArray *history(void);
BOOL rebuildReport(NSString **message);
NSDictionary *takeSnapshot(BOOL daily, NSString **message);
NSDictionary *capacity(void);
