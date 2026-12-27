// m32run --storekit: the StoreKit a guest is answered with in place of the
// system's (ios32::quietStoreKit, installQuietStoreKit in the bridge), asked
// what a shop of the era asks of it.
//
// It answers as a device with In-App Purchases turned off: payments are not
// allowed, a products request comes back with a product for each identifier
// asked for, and paying for one ends in a failed transaction whose error says
// the payment is not allowed. With IOS32_PAYMENTS=1 in the environment -- the
// launcher's "In-App Purchases" switch turned on -- payments are allowed, and the
// payment fails as one through a store that cannot be reached. Every answer is
// sent from the main queue, as StoreKit's are, so the run loop is turned until
// it arrives. One line per answer, "label: value".
#include <Foundation/Foundation.h>
#include <objc/message.h>
#include <objc/runtime.h>

#include <dlfcn.h>

#include <cstdio>
#include <string>
#include <vector>

#include "ios32/objc_bridge.h"

namespace {

void runUntil(bool (^done)(void)) {
    NSDate* until = [NSDate dateWithTimeIntervalSinceNow:2.0];
    while (!done() && [until timeIntervalSinceNow] > 0) {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
    }
}

id send(id o, const char* sel) {
    return o ? ((id (*)(id, SEL))objc_msgSend)(o, sel_registerName(sel)) : nil;
}

id send(id o, SEL sel, id arg) {
    return o ? ((id (*)(id, SEL, id))objc_msgSend)(o, sel, arg) : nil;
}

const char* text(id o) {
    return o ? [[o description] UTF8String] : "(nil)";
}

}  // namespace

int ios32StoreKitProbe() {
    // Set by a marker object's -dealloc; see the watched product below.
    __block int watched_gone = -1;
    @autoreleasepool {
        ios32::quietStoreKit();
        Class queue_class = objc_getClass("SKPaymentQueue");
        Class request_class = objc_getClass("SKProductsRequest");
        Class product_class = objc_getClass("SKProduct");
        Class payment_class = objc_getClass("SKPayment");
        if (!queue_class || !request_class || !product_class || !payment_class) {
            printf("no StoreKit\n");
            return 1;
        }
        printf("payments allowed: %d\n",
               (int)((BOOL (*)(id, SEL))objc_msgSend)(queue_class, @selector(canMakePayments)));

        // A shop asks for its products.
        __block NSArray* products = nil;
        __block NSArray* invalid = nil;
        __block int finished = 0;
        Class delegate_class =
            objc_allocateClassPair([NSObject class], "Ios32StoreKitProbeDelegate", 0);
        class_addMethod(delegate_class, @selector(productsRequest:didReceiveResponse:),
                        imp_implementationWithBlock(^(id, id, id response) {
                            products = [send(response, "products") retain];
                            invalid = [send(response, "invalidProductIdentifiers") retain];
                        }),
                        "v@:@@");
        class_addMethod(delegate_class, @selector(requestDidFinish:),
                        imp_implementationWithBlock(^(id, id) {
                            if (products) ++finished;
                        }),
                        "v@:@");
        objc_registerClassPair(delegate_class);
        id delegate = [[[delegate_class alloc] init] autorelease];
        NSSet* asked = [NSSet setWithObjects:@"com.example.unlockall", @"com.example.coins", nil];
        id request = send([request_class alloc], @selector(initWithProductIdentifiers:), asked);
        send(request, @selector(setDelegate:), delegate);
        send(request, "start");
        runUntil(^bool { return finished > 0; });
        printf("products: %lu\n", (unsigned long)products.count);
        printf("invalid identifiers: %lu\n", (unsigned long)invalid.count);
        printf("then requestDidFinish: %d\n", finished);
        id first = products.firstObject;
        printf("first identifier: %s\n", text(send(first, "productIdentifier")));
        printf("second identifier: %s\n",
               text(products.count > 1 ? send(products[1], "productIdentifier") : nil));
        printf("its title: %s\n", text(send(first, "localizedTitle")));
        printf("its description: \"%s\"\n", text(send(first, "localizedDescription")));
        printf("its price: %s\n", text(send(first, "price")));
        printf("it has a price locale: %d\n", send(first, "priceLocale") != nil);
        printf("an SKProduct: %d\n", (int)[first isKindOfClass:product_class]);
        printf("downloadable: %d\n",
               first ? (int)((BOOL (*)(id, SEL))objc_msgSend)(first, sel_registerName("isDownloadable"))
                     : -1);

        // ...and pays for the first.
        __block long state = -1;
        __block long code = -1;
        __block NSString* domain = nil;
        __block NSString* paid_for = nil;
        Class observer_class =
            objc_allocateClassPair([NSObject class], "Ios32StoreKitProbeObserver", 0);
        class_addMethod(observer_class, @selector(paymentQueue:updatedTransactions:),
                        imp_implementationWithBlock(^(id, id, NSArray* transactions) {
                            id t = transactions.firstObject;
                            state = (long)((NSInteger (*)(id, SEL))objc_msgSend)(
                                t, @selector(transactionState));
                            NSError* e = send(t, "error");
                            code = (long)e.code;
                            domain = [e.domain copy];
                            paid_for = [send(send(t, "payment"), "productIdentifier") copy];
                        }),
                        "v@:@@");
        objc_registerClassPair(observer_class);
        id observer = [[[observer_class alloc] init] autorelease];
        id queue = send(queue_class, "defaultQueue");
        send(queue, @selector(addTransactionObserver:), observer);
        id payment = send(payment_class, @selector(paymentWithProduct:), first);
        printf("the payment is for: %s\n", text(send(payment, "productIdentifier")));
        send(queue, @selector(addPayment:), payment);
        runUntil(^bool { return state >= 0; });
        printf("transaction state: %ld\n", state);
        printf("its error: %s %ld\n", text(domain), code);
        printf("its payment is for: %s\n", text(paid_for));
        send(queue, @selector(removeTransactionObserver:), observer);
        // A product the guest watched with KVO and then let go. Watching makes
        // the object's isa a subclass of the stand-in's class, and the
        // stand-in's -dealloc runs with that isa in place, so it has to go up
        // from its own class: going up from the isa found itself again and
        // released its identifier once a call, until the release met freed
        // memory. A subclass made here stands for KVO's, and a marker held by
        // association says the dealloc got all the way down.
        id watched = first ? [first retain] : nil;
        if (watched) {
            watched_gone = 0;
            Class sub = objc_allocateClassPair(object_getClass(watched),
                                               "Ios32StoreKitProbeWatchedProduct", 0);
            objc_registerClassPair(sub);
            Class marker = objc_allocateClassPair([NSObject class], "Ios32StoreKitProbeMarker", 0);
            class_addMethod(marker, @selector(dealloc), imp_implementationWithBlock(^(id me) {
                                watched_gone = 1;
                                struct objc_super up = {me, [NSObject class]};
                                ((void (*)(struct objc_super*, SEL))objc_msgSendSuper)(
                                    &up, @selector(dealloc));
                            }),
                            "v16@0:8");
            objc_registerClassPair(marker);
            static char kMarker;
            objc_setAssociatedObject(watched, &kMarker, [[[marker alloc] init] autorelease],
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            object_setClass(watched, sub);
        }
        [request release];
        [products release];
        [invalid release];
        [domain release];
        [paid_for release];
        [watched release];
    }
    printf("a watched product let go: %d\n", watched_gone);
    return 0;
}

// m32run --storekit-app DIRECTORY: the StoreKit of a standalone app, where the
// system's own answers and a payment goes to it only when the person has said so
// on the add-on's page. The system's here is this probe's: what would go to a
// store is counted and goes nowhere, and the page's settings are in DIRECTORY.
int ios32StoreKitAppProbe(const char* directory) {
    @autoreleasepool {
        dlopen("/System/Library/Frameworks/StoreKit.framework/StoreKit", RTLD_LAZY);
        Class queue_class = objc_getClass("SKPaymentQueue");
        if (!queue_class) {
            printf("no StoreKit\n");
            return 1;
        }
        static int paid, finished, told;
        static long state, code;
        static NSString* words;
        static id transaction;
        NSMutableArray* observers = [NSMutableArray array];
        auto stand = [](Class c, const char* sel, id block) {
            method_setImplementation(class_getInstanceMethod(c, sel_registerName(sel)),
                                     imp_implementationWithBlock(block));
        };
        stand(queue_class, "addPayment:", ^(id, id) { ++paid; });
        stand(queue_class, "finishTransaction:", ^(id, id) { ++finished; });
        stand(queue_class, "addTransactionObserver:", ^(id, id one) { [observers addObject:one]; });
        stand(queue_class, "transactionObservers", ^NSArray*(id) { return observers; });
        const char* const left[][2] = {{"SKPaymentQueue", "restoreCompletedTransactions"},
                                       {"SKPaymentQueue", "transactions"},
                                       {"SKRequest", "start"},
                                       {"SKProductsRequest", "initWithProductIdentifiers:"}};
        std::vector<IMP> before;
        auto method = [&](size_t i) {
            return method_getImplementation(
                class_getInstanceMethod(objc_getClass(left[i][0]), sel_registerName(left[i][1])));
        };
        for (size_t i = 0; i < std::size(left); ++i) before.push_back(method(i));
        const Method allowed = class_getClassMethod(queue_class, @selector(canMakePayments));
        const IMP systems = method_getImplementation(allowed);

        const std::string host = std::string(directory) + "/host", page = std::string(directory) + "/page";
        ios32::actAsAStandaloneApp(host.c_str(), page.c_str());
        ios32::quietStoreKit();
        size_t same = method_getImplementation(allowed) == systems;
        for (size_t i = 0; i < std::size(left); ++i) same += method(i) == before[i];
        printf("left to the system: %zu of %zu\n", same, std::size(left) + 1);

        Class observer_class = objc_allocateClassPair([NSObject class], "Ios32StoreKitAppObserver", 0);
        class_addMethod(observer_class, @selector(paymentQueue:updatedTransactions:),
                        imp_implementationWithBlock(^(id, id, NSArray* transactions) {
                            ++told;
                            transaction = [transactions.firstObject retain];
                            state = (long)((NSInteger (*)(id, SEL))objc_msgSend)(transaction,
                                                                                 @selector(transactionState));
                            NSError* e = send(transaction, "error");
                            code = (long)e.code;
                            words = [e.localizedDescription copy];
                        }),
                        "v@:@@");
        objc_registerClassPair(observer_class);
        // Made by nobody's initialiser, so they are not let go of either.
        id queue = class_createInstance(queue_class, 0);
        send(queue, @selector(addTransactionObserver:), [[[observer_class alloc] init] autorelease]);
        id payment = [[[objc_getClass("SKMutablePayment") alloc] init] autorelease];
        auto buys = [&](const char* when, bool waits) {
            paid = told = 0;
            send(queue, @selector(addPayment:), payment);
            runUntil(^bool { return told > 0 || !waits; });
            // What is told of a payment is told on a later turn.
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);
            printf("%s: %d sent, %d told\n", when, paid, told);
        };
        buys("nothing was said of purchases", true);
        printf("the transaction: state %ld, error %ld, %s\n", state, code, text(words));
        send(queue, @selector(finishTransaction:), transaction);
        printf("finishing it reaches the system: %d\n", finished);
        NSUserDefaults* defaults = [[[NSUserDefaults alloc] initWithSuiteName:@(page.c_str())] autorelease];
        // The launcher's own switch, which says what an app is told and buys nothing.
        [defaults setBool:YES forKey:@"setting.payments"];
        buys("the launcher's switch is on", true);
        [defaults setBool:YES forKey:@"addon.purchases"];
        buys("purchases are turned on", false);
        id theirs = class_createInstance(objc_getClass("SKPaymentTransaction"), 0);
        send(queue, @selector(finishTransaction:), theirs);
        printf("finishing the system's reaches it: %d\n", finished);
        [defaults setBool:NO forKey:@"addon.purchases"];
        buys("and off again", true);
    }
    return 0;
}
