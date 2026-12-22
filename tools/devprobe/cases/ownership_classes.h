// The methods of ownership.m's two mortals and two self-observers, included
// there once for each pair: DP_MORTAL and DP_SELF_OBSERVER name the classes,
// DPMortal and DPSelfObserver below NSObject, then DPClassicMortal and
// DPClassicSelfObserver below UIResponder. Not a file of cases: build.py
// compiles cases/*.m alone.

@implementation DP_MORTAL {
    DPCase *_case;
    DPTomb *_tomb;
    NSUInteger _bytes;
}

- (instancetype)initWithCase:(DPCase *)c tomb:(DPTomb *)tomb {
    if ((self = [super init])) {
        _case = c;
        _tomb = tomb;
    }
    return self;
}

- (void)dealloc {
    _tomb.dead = YES;
    DPNote(_case, @"dealloc");
}

- (void)willPresentAlertView:(UIAlertView *)alertView {
    DPNote(_case, @"willPresent");
}

- (void)didPresentAlertView:(UIAlertView *)alertView {
    DPNote(_case, @"didPresent");
}

- (void)alertView:(UIAlertView *)alertView clickedButtonAtIndex:(NSInteger)index {
    DPNote(_case, [NSString stringWithFormat:@"clicked:%ld", (long)index]);
}

- (void)alertView:(UIAlertView *)alertView willDismissWithButtonIndex:(NSInteger)index {
    DPNote(_case, [NSString stringWithFormat:@"willDismiss:%ld", (long)index]);
}

- (void)alertView:(UIAlertView *)alertView didDismissWithButtonIndex:(NSInteger)index {
    DPNote(_case, [NSString stringWithFormat:@"didDismiss:%ld", (long)index]);
}

- (void)alertViewCancel:(UIAlertView *)alertView {
    DPNote(_case, @"cancel");
}

- (void)willPresentActionSheet:(UIActionSheet *)sheet {
    DPNote(_case, @"willPresent");
}

- (void)didPresentActionSheet:(UIActionSheet *)sheet {
    DPNote(_case, @"didPresent");
}

- (void)actionSheet:(UIActionSheet *)sheet clickedButtonAtIndex:(NSInteger)index {
    DPNote(_case, [NSString stringWithFormat:@"clicked:%ld", (long)index]);
}

- (void)actionSheet:(UIActionSheet *)sheet willDismissWithButtonIndex:(NSInteger)index {
    DPNote(_case, [NSString stringWithFormat:@"willDismiss:%ld", (long)index]);
}

- (void)actionSheet:(UIActionSheet *)sheet didDismissWithButtonIndex:(NSInteger)index {
    DPNote(_case, [NSString stringWithFormat:@"didDismiss:%ld", (long)index]);
}

- (void)actionSheetCancel:(UIActionSheet *)sheet {
    DPNote(_case, @"cancel");
}

- (void)connection:(NSURLConnection *)connection didReceiveResponse:(NSURLResponse *)response {
    DPNote(_case, [NSString stringWithFormat:@"response:%lld", response.expectedContentLength]);
}

- (void)connection:(NSURLConnection *)connection didReceiveData:(NSData *)data {
    _bytes += data.length;
}

- (void)connectionDidFinishLoading:(NSURLConnection *)connection {
    DPNote(_case, [NSString stringWithFormat:@"finish:%lu", (unsigned long)_bytes]);
}

- (void)connection:(NSURLConnection *)connection didFailWithError:(NSError *)error {
    DPNote(_case, [NSString stringWithFormat:@"fail:%@:%ld", error.domain, (long)error.code]);
}

@end

@implementation DP_SELF_OBSERVER {
    DPCase *_case;
    DPTomb *_tomb;
}

- (instancetype)initWithCase:(DPCase *)c tomb:(DPTomb *)tomb {
    if ((self = [super init])) {
        _case = c;
        _tomb = tomb;
        [self addObserver:self forKeyPath:@"x" options:NSKeyValueObservingOptionNew context:&kObservingX];
    }
    return self;
}

- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary *)change
                       context:(void *)context {
    if (context != &kObservingX) {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        return;
    }
    DPNote(_case, [NSString stringWithFormat:@"changed:%@=%@", keyPath, change[NSKeyValueChangeNewKey]]);
}

- (void)dealloc {
    [self removeObserver:self forKeyPath:@"x" context:&kObservingX];
    _tomb.dead = YES;
    DPNote(_case, @"dealloc");
}

@end
