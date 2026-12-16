#import "Header.h"
#import <dlfcn.h>
#import <objc/runtime.h>
#import "fishhook.h"

@interface NSUserDefaults (SPKSideloadFixPrivate)
- (instancetype)_initWithSuiteName:(NSString *)suiteName container:(NSURL *)container;
- (BOOL)writeSessionData:(id)sessionData extras:(id)extras;
- (id)readSessionDataForAppType:(NSInteger)appType;
- (BOOL)clearSessionDataWithExtras:(id)extras;
@end

static NSString *SPKPersistedSessionDataFilePath(void) {
	NSArray *paths = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES);
	NSString *dirPath = [paths lastObject];
	if (!dirPath) {
		paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
		dirPath = [paths lastObject];
	}
	if (!dirPath) return nil;
	createDirectoryIfNotExists(dirPath);
	return [dirPath stringByAppendingPathComponent:@"spk_sessiondata.bin"];
}

static NSURL *redirectedAppGroupURL(NSString *groupIdentifier) {
	if (!groupIdentifier || ![groupIdentifier isKindOfClass:[NSString class]]) return nil;
	if (![groupIdentifier hasPrefix:@"group"]) return nil;

	NSURL *containerURL = nil;
	if (NSURL *appGroupURL = getAppGroupPathIfExists()) {
		containerURL = [appGroupURL URLByAppendingPathComponent:groupIdentifier];
	} else {
		NSArray *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
		NSString *documentsPath = [paths lastObject];
		if (!documentsPath) return nil;
		NSString *fakePath = [documentsPath stringByAppendingPathComponent:groupIdentifier];
		containerURL = [NSURL fileURLWithPath:fakePath];
	}

	if (containerURL) {
		createDirectoryIfNotExists(containerURL.path);
		NSURL *prefsURL = [[containerURL URLByAppendingPathComponent:@"Library"] URLByAppendingPathComponent:@"Preferences"];
		createDirectoryIfNotExists(prefsURL.path);
	}
	return containerURL;
}

static NSURL *(*orig_IGAppGroupContainerURL)(void) = NULL;
static NSURL *hooked_IGAppGroupContainerURL(void) {
	NSURL *res = orig_IGAppGroupContainerURL ? orig_IGAppGroupContainerURL() : nil;
	if (!res) {
		res = redirectedAppGroupURL(@"group.com.burbn.instagram");
	}
	return res;
}

static NSURL *(*orig_IGAppGroupContainerURLWithAppType)(NSInteger) = NULL;
static NSURL *hooked_IGAppGroupContainerURLWithAppType(NSInteger type) {
	NSURL *res = orig_IGAppGroupContainerURLWithAppType ? orig_IGAppGroupContainerURLWithAppType(type) : nil;
	if (!res) {
		res = redirectedAppGroupURL(@"group.com.burbn.instagram");
	}
	return res;
}

%hook IGProductSaveStatusStore

- (void)prepareIfNeeded {
	@try {
		%orig;
	} @catch (NSException *e) {
		SPKSideloadLog(@"Caught exception in prepareIfNeeded: %@", e);
	}
}

%end

%hook CKContainer
- (id)_setupWithContainerID:(id)a options:(id)b { return nil; }
- (id)_initWithContainerIdentifier:(id)a { return nil; }
%end

%hook CKEntitlements
- (id)initWithEntitlementsDict:(NSDictionary *)entitlements {
	NSMutableDictionary *mutEntitlements = [entitlements mutableCopy];
	[mutEntitlements removeObjectForKey:@"com.apple.developer.icloud-container-environment"];
	[mutEntitlements removeObjectForKey:@"com.apple.developer.icloud-services"];
	return %orig([mutEntitlements copy]);  // why? whatever
}
%end

%hook NSFileManager
- (NSURL *)containerURLForSecurityApplicationGroupIdentifier:(NSString *)groupIdentifier {
	if (NSURL *fakeAppGroupURL = redirectedAppGroupURL(groupIdentifier)) {
		createDirectoryIfNotExists(fakeAppGroupURL.path);
		return fakeAppGroupURL;
	}

	return %orig(groupIdentifier);
}
%end

BOOL isAppExtensionProcess(void) {
	static BOOL cached = NO;
	static dispatch_once_t onceToken;
	dispatch_once(&onceToken, ^{
		cached = ([[NSBundle mainBundle] infoDictionary][@"NSExtension"] != nil);
	});
	return cached;
}

%hook NSUserDefaults

- (id)initWithSuiteName:(NSString *)suiteName {
	if ([suiteName hasPrefix:@"group"]) {
		if (getAppGroupPathIfExists()) {
			if (NSURL *customContainerURL = redirectedAppGroupURL(suiteName)) {
				SPKSideloadLog(@"Redirecting NSUserDefaults initWithSuiteName=%@ to app group container=%@", suiteName, customContainerURL.path);
				return [self _initWithSuiteName:suiteName container:customContainerURL];
			}
		} else {
			static NSMutableSet<NSString *> *loggedSuites = nil;
			static dispatch_once_t logOnce;
			dispatch_once(&logOnce, ^{
				loggedSuites = [NSMutableSet set];
			});
			@synchronized (loggedSuites) {
				if (![loggedSuites containsObject:suiteName]) {
					[loggedSuites addObject:suiteName];
					SPKSideloadLog(@"Mapping group suite %@ to app persistent defaults (no app group entitlement)", suiteName);
				}
			}
			return %orig(nil);
		}
	}
	return %orig(suiteName);
}

- (id)_initWithSuiteName:(NSString *)suiteName container:(NSURL *)container {
	if ([suiteName hasPrefix:@"group"]) {
		if (!getAppGroupPathIfExists()) {
			return %orig(nil, nil);
		}
		if (!container) {
			if (NSURL *customContainerURL = redirectedAppGroupURL(suiteName)) {
				SPKSideloadLog(@"Redirecting NSUserDefaults _initWithSuiteName=%@ to container=%@", suiteName, customContainerURL.path);
				return %orig(suiteName, customContainerURL);
			}
		}
	}
	return %orig(suiteName, container);
}

- (NSDictionary<NSString *, id> *)persistentDomainForName:(NSString *)domainName {
	if ([domainName hasPrefix:@"group"] && !getAppGroupPathIfExists()) {
		NSString *bundleId = [[NSBundle mainBundle] bundleIdentifier];
		if (bundleId.length > 0) {
			return %orig(bundleId);
		}
	}
	return %orig(domainName);
}

- (void)setPersistentDomain:(NSDictionary<NSString *, id> *)domain forName:(NSString *)domainName {
	if ([domainName hasPrefix:@"group"] && !getAppGroupPathIfExists()) {
		NSString *bundleId = [[NSBundle mainBundle] bundleIdentifier];
		if (bundleId.length > 0) {
			NSDictionary *existing = [((NSUserDefaults *)self) persistentDomainForName:bundleId];
			NSMutableDictionary *merged = existing ? [existing mutableCopy] : [NSMutableDictionary dictionary];
			if (domain) {
				[merged addEntriesFromDictionary:domain];
			}
			%orig([merged copy], bundleId);
			return;
		}
	}
	%orig(domain, domainName);
}

- (void)removePersistentDomainForName:(NSString *)domainName {
	if ([domainName hasPrefix:@"group"] && !getAppGroupPathIfExists()) {
		SPKSideloadLog(@"Blocked removePersistentDomainForName:%@ to protect app defaults", domainName);
		return;
	}
	%orig(domainName);
}

- (BOOL)writeSessionData:(id)sessionData extras:(id)extras {
	BOOL ok = %orig(sessionData, extras);
	NSUserDefaults *ud = (NSUserDefaults *)self;
	NSData *raw = [ud dataForKey:@"com.instagram.usersession.sessiondata"];
	if (raw.length > 0) {
		NSString *backupPath = SPKPersistedSessionDataFilePath();
		if (backupPath) {
			NSError *writeErr = nil;
			BOOL wrote = [raw writeToFile:backupPath options:NSDataWritingAtomic error:&writeErr];
			SPKSideloadLog(@"writeSessionData ok=%d rawBytes=%lu backupWrote=%d err=%@", ok, (unsigned long)raw.length, wrote, writeErr);
		}
	} else {
		SPKSideloadLog(@"writeSessionData ok=%d rawBytes=0", ok);
	}
	[ud synchronize];
	return ok;
}

- (id)readSessionDataForAppType:(NSInteger)appType {
	NSUserDefaults *ud = (NSUserDefaults *)self;
	if (appType == 0 && ![ud dataForKey:@"com.instagram.usersession.sessiondata"]) {
		NSString *backupPath = SPKPersistedSessionDataFilePath();
		if (backupPath) {
			NSData *backupData = [NSData dataWithContentsOfFile:backupPath];
			if (backupData.length > 0) {
				[ud setObject:backupData forKey:@"com.instagram.usersession.sessiondata"];
				[ud synchronize];
				SPKSideloadLog(@"Restored com.instagram.usersession.sessiondata (%lu bytes) from %@", (unsigned long)backupData.length, backupPath);
			}
		}
	}
	id res = %orig(appType);
	SPKSideloadLog(@"readSessionDataForAppType:%ld -> %@", (long)appType, res ? @"NON-NIL" : @"NIL");
	return res;
}

- (BOOL)clearSessionDataWithExtras:(id)extras {
	SPKSideloadLog(@"clearSessionDataWithExtras:%@ stack=%@", extras, [NSThread callStackSymbols]);
	NSString *backupPath = SPKPersistedSessionDataFilePath();
	if (backupPath) {
		[[NSFileManager defaultManager] removeItemAtPath:backupPath error:nil];
	}
	return %orig(extras);
}

%end

static id SPKGetAuthStoreIvar(id authService) {
	if (!authService) return nil;
	Ivar ivar = class_getInstanceVariable([authService class], "_authStore");
	return ivar ? object_getIvar(authService, ivar) : nil;
}

static void SPKEnsureAuthStoreIvar(id authService) {
	if (!authService) return;
	Ivar ivar = class_getInstanceVariable([authService class], "_authStore");
	if (!ivar) return;
	if (!object_getIvar(authService, ivar)) {
		object_setIvar(authService, ivar, [NSUserDefaults standardUserDefaults]);
		SPKSideloadLog(@"IGAuthService injected standardUserDefaults into nil _authStore");
	}
}

%hook IGAuthService

- (id)initWithSessionData:(id)data {
	NSUserDefaults *fallbackStore = [NSUserDefaults standardUserDefaults];
	id effectiveData = data;
	NSArray *incomingUsers = nil;
	if (effectiveData && [effectiveData respondsToSelector:@selector(users)]) {
		@try { incomingUsers = [effectiveData performSelector:@selector(users)]; } @catch (NSException *e) {}
	}
	if (!effectiveData || incomingUsers.count == 0) {
		if ([fallbackStore respondsToSelector:@selector(readSessionDataForAppType:)]) {
			id restored = [fallbackStore readSessionDataForAppType:0];
			if (restored) {
				NSArray *restoredUsers = nil;
				if ([restored respondsToSelector:@selector(users)]) {
					@try { restoredUsers = [restored performSelector:@selector(users)]; } @catch (NSException *e) {}
				}
				if (restoredUsers.count > 0) {
					effectiveData = restored;
					SPKSideloadLog(@"IGAuthService restored persisted IGSessionData (users=%lu) before init", (unsigned long)restoredUsers.count);
				}
			}
		}
	}

	id res = %orig(effectiveData);
	if (res) {
		SPKEnsureAuthStoreIvar(res);
		id authStore = SPKGetAuthStoreIvar(res);
		NSArray *users = nil;
		@try { users = [res performSelector:@selector(usersSortedByAccessTime)]; } @catch (NSException *e) {}
		SPKSideloadLog(@"IGAuthService initWithSessionData:%@ authStore=%@ usersCount=%lu",
			effectiveData ? NSStringFromClass([effectiveData class]) : @"nil",
			authStore ? NSStringFromClass([authStore class]) : @"nil",
			(unsigned long)users.count);
	}
	return res;
}

- (void)_archive {
	SPKEnsureAuthStoreIvar((id)self);
	NSArray *users = nil;
	@try { users = [(id)self performSelector:@selector(usersSortedByAccessTime)]; } @catch (NSException *e) {}
	SPKSideloadLog(@"IGAuthService _archive usersCount=%lu", (unsigned long)users.count);
	%orig;
}

- (void)removeUser:(id)user {
	SPKSideloadLog(@"IGAuthService removeUser:%@ stack=%@", user, [NSThread callStackSymbols]);
	%orig(user);
}

- (void)reloadPersistedAutheticatedSessionsData {
	SPKEnsureAuthStoreIvar((id)self);
	%orig;
	NSArray *users = nil;
	@try { users = [(id)self performSelector:@selector(usersSortedByAccessTime)]; } @catch (NSException *e) {}
	SPKSideloadLog(@"IGAuthService reloadPersistedAutheticatedSessionsData usersCount=%lu", (unsigned long)users.count);
}

%end

%hook IGActiveUserSessions

- (void)initiateUserSessionAtColdStart:(id)pk {
	SPKSideloadLog(@"IGActiveUserSessions initiateUserSessionAtColdStart: pk=%@", pk);
	%orig(pk);
	id sess = nil;
	@try { sess = [(id)self performSelector:@selector(presentedUserSession)]; } @catch (NSException *e) {}
	SPKSideloadLog(@"IGActiveUserSessions after coldStart presentedUserSession=%@", sess ? @"NON-NIL" : @"NIL");
}

- (void)endPresentedUserSession {
	SPKSideloadLog(@"IGActiveUserSessions endPresentedUserSession");
	%orig;
}

- (void)terminatePresentedUserSession {
	SPKSideloadLog(@"IGActiveUserSessions terminatePresentedUserSession");
	%orig;
}

- (void)endAndTerminateUserSessionForUserPk:(id)pk {
	SPKSideloadLog(@"IGActiveUserSessions endAndTerminateUserSessionForUserPk:%@", pk);
	%orig(pk);
}

%end

%hook IGAuthHeaderStore

- (id)initWithKeyChainStore:(id)store storeName:(id)storeName keychainKey:(id)key scheduler:(id)sched {
	id res = %orig(store, storeName, key, sched);
	SPKSideloadLog(@"IGAuthHeaderStore init storeName=%@ keychainKey=%@ store=%@", storeName, key, store ? NSStringFromClass([store class]) : @"nil");
	return res;
}

%end

%hook IGUserSessionManager

- (id)initWithDeviceSession:(id)dev initialUserPK:(id)pk authenticatorBuilder:(id)builder {
	SPKSideloadLog(@"IGUserSessionManager init initialUserPK=%@", pk);
	return %orig(dev, pk, builder);
}

%end

%ctor {
	%init;
	SPKSideloadLog(@"SideloadFix ctor: hooks initialized");

	void *sym = dlsym(RTLD_DEFAULT, "IGAppGroupContainerURL");
	if (sym) {
		orig_IGAppGroupContainerURL = (NSURL *(*)(void))sym;
	}
	void *symType = dlsym(RTLD_DEFAULT, "IGAppGroupContainerURLWithAppType");
	if (symType) {
		orig_IGAppGroupContainerURLWithAppType = (NSURL *(*)(NSInteger))symType;
	}
	struct rebinding appGroupRebinds[2] = {
		{"IGAppGroupContainerURL", (void *)hooked_IGAppGroupContainerURL, NULL},
		{"IGAppGroupContainerURLWithAppType", (void *)hooked_IGAppGroupContainerURLWithAppType, NULL}
	};
	rebind_symbols(appGroupRebinds, 2);
}
