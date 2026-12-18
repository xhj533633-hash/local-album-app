#import <Foundation/Foundation.h>

// A successful listing (including an empty array) is required. A path or
// startAccessingSecurityScopedResource alone cannot establish readability.
static inline BOOL LAListSharedFolder(NSURL *url, NSError **error) {
    NSNumber *directory = nil;
    if (!url.isFileURL ||
        ![url getResourceValue:&directory forKey:NSURLIsDirectoryKey error:error] ||
        !directory.boolValue) return NO;
    return [[NSFileManager defaultManager] contentsOfDirectoryAtURL:url
        includingPropertiesForKeys:@[] options:0 error:error] != nil;
}

static inline NSString *LAFolderError(NSString *stage, NSError *error) {
    return error ? [NSString stringWithFormat:@"%@ (%@ %ld) %@", stage,
        error.domain, (long)error.code, error.localizedDescription] : stage;
}
