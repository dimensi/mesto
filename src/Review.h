#import "Scan.h"
extern _Atomic(bool) reviewing;
NSString *brief(NSArray *history);
NSDictionary *askChatGPT(NSArray *history);
NSDictionary *reviewLast(NSString **error);
BOOL automaticReview(void);
