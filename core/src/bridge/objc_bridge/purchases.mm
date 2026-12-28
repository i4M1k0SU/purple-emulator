// Part of core/src/bridge/objc_bridge.mm: a payment that fails, and the App Store where the process is the guest's own.

// What a payment that is not sent comes to. The observers are told of a
// transaction in the failed state. Saying nothing leaves a shop on its
// processing notice for good: it waits for -paymentQueue:updatedTransactions:
// and nothing else ends the wait.
//
// The transaction is a subclass of the real one answering only what an observer
// asks of a failure, so that a guest testing its class or asking for its payment
// gets what it would have.
static Class failedTransactionClass() {
    static Class made = [] {
        Class base = objc_getClass("SKPaymentTransaction");
        if (!base) return (Class)nil;
        Class c = objc_allocateClassPair(base, "Ios32FailedPaymentTransaction", 0);
        if (!c) return objc_getClass("Ios32FailedPaymentTransaction");
        class_addIvar(c, "ios32_payment", sizeof(id), alignof(id), "@");
        class_addIvar(c, "ios32_error", sizeof(id), alignof(id), "@");
        objc_registerClassPair(c);
        Ivar payment = class_getInstanceVariable(c, "ios32_payment");
        Ivar error = class_getInstanceVariable(c, "ios32_error");
        class_addMethod(c, @selector(transactionState), imp_implementationWithBlock(^NSInteger(id) {
                            return 2;  // SKPaymentTransactionStateFailed
                        }),
                        "q16@0:8");
        class_addMethod(c, @selector(error), imp_implementationWithBlock(^NSError*(id me) {
                            return object_getIvar(me, error);
                        }),
                        "@16@0:8");
        class_addMethod(c, @selector(payment), imp_implementationWithBlock(^id(id me) {
                            return object_getIvar(me, payment);
                        }),
                        "@16@0:8");
        for (SEL nothing : {@selector(transactionIdentifier), @selector(transactionDate),
                            @selector(originalTransaction), @selector(transactionReceipt)}) {
            class_addMethod(c, nothing, imp_implementationWithBlock(^id(id) { return nil; }), "@16@0:8");
        }
        class_addMethod(c, @selector(downloads),
                        imp_implementationWithBlock(^NSArray*(id) { return @[]; }), "@16@0:8");
        // Up from the class this is, not from the object's isa. A guest that
        // observes one of these with KVO gives it an NSKVONotifying_ subclass,
        // NSKVODeallocate runs this dealloc with that isa still in place, and
        // "the isa's superclass" is this class again: the block called itself,
        // releasing the ivar each time, until the release landed on freed
        // memory. The same holds for the other classes made for the store.
        class_addMethod(c, @selector(dealloc), imp_implementationWithBlock(^(id me) {
                            [object_getIvar(me, payment) release];
                            [object_getIvar(me, error) release];
                            struct objc_super up = {me, class_getSuperclass(c)};
                            ((void (*)(struct objc_super*, SEL))objc_msgSendSuper)(&up,
                                                                                   @selector(dealloc));
                        }),
                        "v16@0:8");
        return c;
    }();
    return made;
}

// The transactions made here that the app has not finished, which is what a queue
// holds: one is told of and may be finished much later, when an alert is put
// away.
static NSMutableArray* unfinishedTransactions() {
    static NSMutableArray* const kept = [NSMutableArray new];
    return kept;
}

static void finishedTransaction(id transaction) {
    @synchronized(unfinishedTransactions()) {
        [unfinishedTransactions() removeObjectIdenticalTo:transaction];
    }
}

// Has those of `observers` told, on a turn of the main queue as StoreKit tells
// them, that `payment` failed for the reason SKErrorDomain has under `code`.
static void failThePayment(id queue, id payment, NSInteger code, NSString* words,
                           NSArray* (^observers)(void)) {
    Class failed = failedTransactionClass();
    if (!failed) return;
    id transaction = class_createInstance(failed, 0);
    object_setIvar(transaction, class_getInstanceVariable(failed, "ios32_payment"), [payment retain]);
    object_setIvar(transaction, class_getInstanceVariable(failed, "ios32_error"),
                   [[NSError alloc] initWithDomain:@"SKErrorDomain"
                                              code:code
                                          userInfo:@{NSLocalizedDescriptionKey : words}]);
    dispatch_async(dispatch_get_main_queue(), ^{
        const SEL updated = @selector(paymentQueue:updatedTransactions:);
        NSArray* list = @[ transaction ];
        @synchronized(unfinishedTransactions()) {
            [unfinishedTransactions() addObject:transaction];
        }
        for (id one in observers()) {
            if ([one respondsToSelector:updated])
                ((void (*)(id, SEL, id, id))objc_msgSend)(one, updated, queue, list);
        }
        [transaction release];
    });
}

// The App Store itself, for a standalone app.
//
// To the system its process is the app the store sold, so what StoreKit says to
// the store is said in that app's name: the products are the app's, with their
// prices, a restore finds what the person bought in it, and a payment is charged
// to them. All but the last costs nothing and goes to the system as it is. A
// payment does when the person has said so, on the add-on's page in the Settings
// app, and the system asks them again before each. Until then it is not sent, and
// fails as one does where In-App Purchases are not allowed.
//
// That is asked at each payment, since the page may be opened while the app is in
// the background. -addPayment: is where every payment comes by: read in iOS
// 16.4's StoreKit, nothing else hands one to storekitd, and a purchase begun on
// the app's page in the App Store is added by it too.
static void letTheStoreThrough(Class queue) {
    using Take = void (*)(id, SEL, id);
    const SEL add = @selector(addPayment:), finish = @selector(finishTransaction:);
    Method adds = class_getInstanceMethod(queue, add), finishes = class_getInstanceMethod(queue, finish);
    if (!adds || !finishes) return;
    const Take pay = (Take)method_getImplementation(adds);
    method_setImplementation(adds, imp_implementationWithBlock(^(id self, id payment) {
                                 if (purchasesReachTheStore()) {
                                     NSLog(@"ios32: the app asked to buy something; the App Store is asked");
                                     pay(self, add, payment);
                                     return;
                                 }
                                 NSLog(@"ios32: the app asked to buy something; purchases are turned off "
                                       @"on the add-on's page, so it fails");
                                 failThePayment(self, payment, 4 /* SKErrorPaymentNotAllowed */,
                                                hostWords(@"In-App Purchases are turned off in "
                                                           "Settings, under Purple Addon."),
                                                ^{ return (NSArray*)((id (*)(id, SEL))objc_msgSend)(
                                                       self, sel_registerName("transactionObservers")); });
                             }));
    // The queue never had the ones made here.
    const Take done = (Take)method_getImplementation(finishes);
    method_setImplementation(finishes, imp_implementationWithBlock(^(id self, id transaction) {
                                 if (![transaction isKindOfClass:failedTransactionClass()])
                                     done(self, finish, transaction);
                                 else finishedTransaction(transaction);
                             }));
    NSLog(@"ios32: the App Store answers for products and past purchases");
}
