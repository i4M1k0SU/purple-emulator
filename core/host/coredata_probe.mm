// m32run --coredata: the seed-store path of ObjCBridge::seedStoreOptions,
// against stores made here with the Core Data this host has.
//
// A store an old framework wrote is imitated by stamping a real one with an
// old NSPersistenceFrameworkVersion and hashes nothing today computes. Two
// shapes, the two the bridge tells apart: the model and the store hold the
// same entities and only the hashes drifted, and the model has an entity the
// store lacks, which only a migration adds.
#include <CoreData/CoreData.h>
#include <Foundation/Foundation.h>

#include <sqlite3.h>

#include <cstdio>
#include <string>
#include <vector>

#include "ios32/objc_bridge.h"

namespace {

NSEntityDescription* entity(NSString* name, NSString* attribute) {
    NSEntityDescription* e = [[[NSEntityDescription alloc] init] autorelease];
    e.name = name;
    e.managedObjectClassName = @"NSManagedObject";
    NSAttributeDescription* a = [[[NSAttributeDescription alloc] init] autorelease];
    a.name = attribute;
    a.attributeType = NSInteger32AttributeType;
    a.optional = YES;
    e.properties = @[a];
    return e;
}

NSManagedObjectModel* model(BOOL with_ads) {
    NSManagedObjectModel* m = [[[NSManagedObjectModel alloc] init] autorelease];
    NSMutableArray* es = [NSMutableArray arrayWithObject:entity(@"Money", @"amount")];
    if (with_ads) [es addObject:entity(@"AdMessage", @"shown")];
    m.entities = es;
    return m;
}

// A store holding one Money row, then stamped as an old framework's.
bool makeOldStore(NSURL* url) {
    [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
    NSPersistentStoreCoordinator* psc =
        [[[NSPersistentStoreCoordinator alloc] initWithManagedObjectModel:model(NO)] autorelease];
    NSError* err = nil;
    NSDictionary* single = @{NSSQLitePragmasOption: @{@"journal_mode": @"DELETE"}};
    if (![psc addPersistentStoreWithType:NSSQLiteStoreType configuration:nil URL:url
                                 options:single error:&err]) {
        return false;
    }
    NSManagedObjectContext* moc = [[[NSManagedObjectContext alloc]
        initWithConcurrencyType:NSPrivateQueueConcurrencyType] autorelease];
    moc.persistentStoreCoordinator = psc;
    __block bool saved = false;
    [moc performBlockAndWait:^{
        NSManagedObject* o = [NSEntityDescription insertNewObjectForEntityForName:@"Money"
                                                           inManagedObjectContext:moc];
        [o setValue:@42 forKey:@"amount"];
        saved = [moc save:nil];
    }];
    for (NSPersistentStore* s in psc.persistentStores) [psc removePersistentStore:s error:nil];
    if (!saved) return false;
    NSMutableDictionary* meta = [[[NSPersistentStoreCoordinator
        metadataForPersistentStoreOfType:NSSQLiteStoreType URL:url options:nil error:nil]
        mutableCopy] autorelease];
    meta[@"NSPersistenceFrameworkVersion"] = @248;
    uint8_t junk[32];
    memset(junk, 0x5a, sizeof junk);
    meta[@"NSStoreModelVersionHashes"] = @{@"Money": [NSData dataWithBytes:junk length:32]};
    // Written into the store's own metadata row rather than through
    // +setMetadata:..., which stamps today's framework version over the one
    // given -- and an old version is the whole of what is being imitated.
    NSData* plist = [NSPropertyListSerialization dataWithPropertyList:meta
                                                               format:NSPropertyListBinaryFormat_v1_0
                                                              options:0
                                                                error:nil];
    sqlite3* db = nullptr;
    if (!plist || sqlite3_open(url.path.UTF8String, &db) != SQLITE_OK) return false;
    sqlite3_stmt* st = nullptr;
    bool ok = sqlite3_prepare_v2(db, "UPDATE Z_METADATA SET Z_PLIST = ?", -1, &st, nullptr) ==
              SQLITE_OK;
    if (ok) {
        sqlite3_bind_blob(st, 1, plist.bytes, static_cast<int>(plist.length), SQLITE_TRANSIENT);
        ok = sqlite3_step(st) == SQLITE_DONE;
        sqlite3_finalize(st);
    }
    sqlite3_close(db);
    return ok;
}

// Opened the way the guest opens it, after the bridge has had its say.
// Answers whether it opened, and whether an object of `entity_name` could be
// saved into it.
void open(ios32::ObjCBridge& bridge, NSURL* url, BOOL with_ads, NSDictionary* asked,
          bool* opened, bool* saved, NSString* entity_name, NSUInteger* rows) {
    *opened = *saved = false;
    *rows = 0;
    NSPersistentStoreCoordinator* psc = [[[NSPersistentStoreCoordinator alloc]
        initWithManagedObjectModel:model(with_ads)] autorelease];
    NSDictionary* use = (NSDictionary*)bridge.seedStoreOptions(
        (void*)psc, (void*)NSSQLiteStoreType, nullptr, (void*)url, (void*)asked);
    if (!use) use = asked;
    NSError* err = nil;
    if (![psc addPersistentStoreWithType:NSSQLiteStoreType configuration:nil URL:url
                                 options:use error:&err]) {
        printf("    (%s)\n", err.localizedDescription.UTF8String ?: "?");
        return;
    }
    *opened = true;
    NSManagedObjectContext* moc = [[[NSManagedObjectContext alloc]
        initWithConcurrencyType:NSPrivateQueueConcurrencyType] autorelease];
    moc.persistentStoreCoordinator = psc;
    __block bool ok = false;
    __block NSUInteger kept = 0;
    [moc performBlockAndWait:^{
        // The seed's own row first, which a migration has to have carried.
        NSFetchRequest* f = [NSFetchRequest fetchRequestWithEntityName:@"Money"];
        kept = [moc countForFetchRequest:f error:nil];
        NSManagedObject* o = [NSEntityDescription insertNewObjectForEntityForName:entity_name
                                                           inManagedObjectContext:moc];
        (void)o;
        ok = [moc save:nil];
    }];
    *saved = ok;
    *rows = kept == NSNotFound ? 0 : kept;
}

}  // namespace

// A real app's seed and models, given on the command line: the seed is copied,
// opened through seedStoreOptions with the merged models as the guest would,
// and every entity's row count is printed before and after.
int ios32CoreDataSeedReplay(ios32::ObjCBridge& bridge, const std::vector<std::string>& args) {
    @autoreleasepool {
        if (args.size() < 2) {
            printf("  usage: --coredata <seed.sqlite> <model.mom>...\n");
            return 1;
        }
        NSMutableArray* models = [NSMutableArray array];
        for (size_t i = 1; i < args.size(); ++i) {
            NSURL* u = [NSURL fileURLWithPath:@(args[i].c_str())];
            if (NSManagedObjectModel* m = [[[NSManagedObjectModel alloc] initWithContentsOfURL:u]
                    autorelease]) {
                [models addObject:m];
            } else {
                printf("  could not read %s\n", args[i].c_str());
                return 1;
            }
        }
        NSManagedObjectModel* merged = [NSManagedObjectModel modelByMergingModels:models];
        NSString* dir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"ios32-coredata-replay"];
        [[NSFileManager defaultManager] removeItemAtPath:dir error:nil];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES
                                                   attributes:nil error:nil];
        NSURL* url = [NSURL fileURLWithPath:[dir stringByAppendingPathComponent:@"Seed.sqlite"]];
        if (![[NSFileManager defaultManager] copyItemAtURL:[NSURL fileURLWithPath:@(args[0].c_str())]
                                                     toURL:url error:nil]) {
            printf("  could not copy the seed\n");
            return 1;
        }
        auto counts = [&](const char* when) {
            sqlite3* db = nullptr;
            if (sqlite3_open(url.path.UTF8String, &db) != SQLITE_OK) return;
            printf("  %s:", when);
            for (NSEntityDescription* e in merged.entities) {
                NSString* q = [NSString stringWithFormat:@"SELECT COUNT(*) FROM Z%@",
                                                         e.name.uppercaseString];
                sqlite3_stmt* st = nullptr;
                long long n = -1;
                if (sqlite3_prepare_v2(db, q.UTF8String, -1, &st, nullptr) == SQLITE_OK &&
                    sqlite3_step(st) == SQLITE_ROW) {
                    n = sqlite3_column_int64(st, 0);
                }
                if (st) sqlite3_finalize(st);
                printf(" %s=%lld", e.name.UTF8String, n);
            }
            printf("\n");
            sqlite3_close(db);
        };
        counts("before");
        NSPersistentStoreCoordinator* psc = [[[NSPersistentStoreCoordinator alloc]
            initWithManagedObjectModel:merged] autorelease];
        NSDictionary* asked = @{NSMigratePersistentStoresAutomaticallyOption: @YES};
        NSDictionary* use = (NSDictionary*)bridge.seedStoreOptions(
            (void*)psc, (void*)NSSQLiteStoreType, nullptr, (void*)url, (void*)asked);
        if (!use) use = asked;
        NSError* err = nil;
        const bool opened = [psc addPersistentStoreWithType:NSSQLiteStoreType configuration:nil
                                                         URL:url options:use error:&err] != nil;
        printf("  opened: %s%s%s\n", opened ? "yes" : "no", opened ? "" : " -- ",
               opened ? "" : (err.localizedDescription.UTF8String ?: "?"));
        for (NSPersistentStore* st in psc.persistentStores) [psc removePersistentStore:st error:nil];
        counts("after");
    }
    return 0;
}

int ios32CoreDataSeedProbe(ios32::ObjCBridge& bridge) {
    @autoreleasepool {
        NSString* dir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"ios32-coredata-probe"];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES
                                                   attributes:nil error:nil];
        NSURL* url = [NSURL fileURLWithPath:[dir stringByAppendingPathComponent:@"Seed.sqlite"]];
        bool opened = false, saved = false;
        NSUInteger rows = 0;

        if (!makeOldStore(url)) {
            printf("  could not make the old store\n");
            return 1;
        }
        open(bridge, url, NO, nil, &opened, &saved, @"Money", &rows);
        printf("  a seed store whose hashes drifted: %s, %s, %lu seed row(s)\n",
               opened ? "opened" : "refused", saved ? "saves" : "does not save",
               (unsigned long)rows);

        if (!makeOldStore(url)) {
            printf("  could not make the old store\n");
            return 1;
        }
        open(bridge, url, YES, @{NSMigratePersistentStoresAutomaticallyOption: @YES}, &opened,
             &saved, @"AdMessage", &rows);
        printf("  a seed store without a later model's entity: %s, %s, %lu seed row(s)\n",
               opened ? "opened" : "refused",
               saved ? "the new entity saves" : "the new entity does not save",
               (unsigned long)rows);

        [[NSFileManager defaultManager] removeItemAtPath:dir error:nil];
    }
    return 0;
}
