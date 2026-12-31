#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
/// Runs block inside @try/@catch. Returns nil on success,
/// or "name: reason" when an NSException was caught.
/// Swift cannot catch NSExceptions; a signer-injected
/// file-import fix (LCSign 修复文件导入) can make
/// UIDocumentPicker creation/presentation raise, which
/// previously crashed the app on tapping 挂载文件夹.
NSString *_Nullable PBRunCatchingException(void (^block)(void));
NS_ASSUME_NONNULL_END
