#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSNotificationName const TerminusLogDidChangeNotification;

NSString *TerminusLogText(void);
BOOL TerminusExploitReady(void);
BOOL TerminusRemoteReady(void);
BOOL TerminusRunExploit(void);
BOOL TerminusInitRemoteCall(void);

BOOL TerminusSpeedIsOn(void);
BOOL TerminusSpeedStart(void);
void TerminusSpeedStop(void);

NS_ASSUME_NONNULL_END
