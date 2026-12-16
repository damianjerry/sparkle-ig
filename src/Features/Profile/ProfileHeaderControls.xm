#import "../../Utils.h"
#import <objc/runtime.h>
#import "../../App/SPKPerfMeter.h"

static const void *kSPKProfileHeaderSavedHiddenKey = &kSPKProfileHeaderSavedHiddenKey;
static const void *kSPKProfileHeaderSavedAlphaKey = &kSPKProfileHeaderSavedAlphaKey;

// Tracks whether we've ever hidden anything, so the disabled/default case can
// skip the subtree walk entirely (and only pays it once to restore after a
// toggle-off).
static BOOL sSPKProfileControlsEverApplied = NO;

static BOOL SPKStringContainsMuse(NSString *value) {
    if (![value isKindOfClass:[NSString class]] || value.length == 0)
        return NO;
    return [value rangeOfString:@"muse" options:NSCaseInsensitiveSearch].location != NSNotFound;
}

static BOOL SPKViewTreeIsMuseButton(UIView *view, NSUInteger depth) {
    if (!view || depth > 12)
        return NO;

    if (SPKStringContainsMuse(view.accessibilityIdentifier) ||
        SPKStringContainsMuse(view.accessibilityLabel) ||
        SPKStringContainsMuse(NSStringFromClass(view.class))) {
        return YES;
    }

    if ([view isKindOfClass:[UIControl class]]) {
        UIControl *control = (UIControl *)view;
        for (id target in control.allTargets) {
            NSArray<NSString *> *actions = [control actionsForTarget:target forControlEvent:control.allControlEvents];
            for (NSString *action in actions) {
                if (SPKStringContainsMuse(action))
                    return YES;
            }
        }
    }

    for (UIGestureRecognizer *gr in view.gestureRecognizers) {
        if (SPKStringContainsMuse(gr.description))
            return YES;
    }

    for (UIView *sub in view.subviews) {
        if (SPKViewTreeIsMuseButton(sub, depth + 1))
            return YES;
    }
    return NO;
}

static BOOL SPKBarButtonItemIsMuse(UIBarButtonItem *item) {
    if (![item isKindOfClass:[UIBarButtonItem class]])
        return NO;

    if (item.action && SPKStringContainsMuse(NSStringFromSelector(item.action)))
        return YES;

    if (SPKStringContainsMuse(item.accessibilityIdentifier) ||
        SPKStringContainsMuse(item.accessibilityLabel) ||
        SPKStringContainsMuse(item.title)) {
        return YES;
    }

    if (item.customView && SPKViewTreeIsMuseButton(item.customView, 0))
        return YES;

    return NO;
}

static NSArray *SPKFilterMuseBarButtonItems(NSArray *items, BOOL logKept) {
    if (![items isKindOfClass:[NSArray class]] || items.count == 0)
        return items;

    NSMutableArray *filtered = [NSMutableArray arrayWithCapacity:items.count];
    NSUInteger removedCount = 0;
    for (id item in items) {
        if ([item isKindOfClass:[UIBarButtonItem class]] && SPKBarButtonItemIsMuse((UIBarButtonItem *)item)) {
            removedCount++;
            UIBarButtonItem *bbi = (UIBarButtonItem *)item;
            SPKLog(@"Profile", @"[Sparkle ProfileHeader]: Removed Muse bar button item (action=%@, id=%@, label=%@, customView=%@)",
                   bbi.action ? NSStringFromSelector(bbi.action) : @"nil",
                   bbi.accessibilityIdentifier ?: @"nil",
                   bbi.accessibilityLabel ?: @"nil",
                   bbi.customView ? NSStringFromClass(bbi.customView.class) : @"nil");
            continue;
        }
        [filtered addObject:item];
    }

    if (removedCount == 0 && logKept) {
        NSMutableArray<NSString *> *desc = [NSMutableArray arrayWithCapacity:items.count];
        for (id item in items) {
            if ([item isKindOfClass:[UIBarButtonItem class]]) {
                UIBarButtonItem *bbi = (UIBarButtonItem *)item;
                NSString *cvId = bbi.customView.accessibilityIdentifier ?: @"";
                NSString *cvLabel = bbi.customView.accessibilityLabel ?: @"";
                NSString *act = bbi.action ? NSStringFromSelector(bbi.action) : @"";
                [desc addObject:[NSString stringWithFormat:@"{act=%@ id=%@/%@ lbl=%@/%@ cv=%@}",
                                 act, bbi.accessibilityIdentifier ?: @"", cvId,
                                 bbi.accessibilityLabel ?: @"", cvLabel,
                                 bbi.customView ? NSStringFromClass(bbi.customView.class) : @"nil"]];
            }
        }
        SPKLog(@"Profile", @"[Sparkle ProfileHeader]: Nav items kept (%lu): %@", (unsigned long)items.count, [desc componentsJoinedByString:@", "]);
    }
    return removedCount > 0 ? [filtered copy] : items;
}

static BOOL SPKProfileViewIsThreadsButton(UIView *view) {
    NSString *identifier = view.accessibilityIdentifier ?: @"";
    if ([identifier isEqualToString:@"profile-app-switch-button"])
        return YES;
    NSString *label = view.accessibilityLabel ?: @"";
    if ([label rangeOfString:@"switch to threads" options:NSCaseInsensitiveSearch].location != NSNotFound)
        return YES;
    return NO;
}

static BOOL SPKProfileViewIsNotesBubble(UIView *view) {
    NSString *className = NSStringFromClass(view.class);
    return [className containsString:@"IGDirectNotesThoughtBubbleView"];
}

static void SPKApplyProfileHeaderVisibility(UIView *view, BOOL hideThreads, BOOL hideNotes) {
    if (!view)
        return;
    BOOL shouldHide = (hideThreads && SPKProfileViewIsThreadsButton(view)) ||
                      (hideNotes && SPKProfileViewIsNotesBubble(view)) ||
                      SPKStringContainsMuse(view.accessibilityIdentifier) ||
                      SPKStringContainsMuse(view.accessibilityLabel);
    NSNumber *savedHidden = objc_getAssociatedObject(view, kSPKProfileHeaderSavedHiddenKey);
    NSNumber *savedAlpha = objc_getAssociatedObject(view, kSPKProfileHeaderSavedAlphaKey);

    if (shouldHide) {
        if (!savedHidden) {
            objc_setAssociatedObject(view, kSPKProfileHeaderSavedHiddenKey, @(view.hidden), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(view, kSPKProfileHeaderSavedAlphaKey, @(view.alpha), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        view.hidden = YES;
        view.alpha = 0.0;
        return;
    }

    if (savedHidden || savedAlpha) {
        if (savedHidden)
            view.hidden = savedHidden.boolValue;
        if (savedAlpha)
            view.alpha = savedAlpha.doubleValue;
        objc_setAssociatedObject(view, kSPKProfileHeaderSavedHiddenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(view, kSPKProfileHeaderSavedAlphaKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static void SPKApplyProfileHeaderControlsInTree(UIView *view, BOOL hideThreads, BOOL hideNotes, NSUInteger depth) {
    if (!view || depth > 40)
        return;
    SPKApplyProfileHeaderVisibility(view, hideThreads, hideNotes);
    for (UIView *sub in view.subviews) {
        SPKApplyProfileHeaderControlsInTree(sub, hideThreads, hideNotes, depth + 1);
    }
}

static void SPKStripMuseFromNavigationItem(UINavigationItem *navItem) {
    if (!navItem)
        return;
    NSArray<UIBarButtonItem *> *rightItems = navItem.rightBarButtonItems;
    if (rightItems.count > 0) {
        NSArray<UIBarButtonItem *> *filteredRight = SPKFilterMuseBarButtonItems(rightItems, NO);
        if (filteredRight != rightItems) {
            navItem.rightBarButtonItems = filteredRight;
        }
    }
    NSArray<UIBarButtonItem *> *leftItems = navItem.leftBarButtonItems;
    if (leftItems.count > 0) {
        NSArray<UIBarButtonItem *> *filteredLeft = SPKFilterMuseBarButtonItems(leftItems, NO);
        if (filteredLeft != leftItems) {
            navItem.leftBarButtonItems = filteredLeft;
        }
    }
}

// Applied only when a profile is on screen — never on the per-view, app-wide layout path
static void SPKApplyProfileHeaderControls(UIViewController *vc) {
    SPKStripMuseFromNavigationItem(vc.navigationItem);
    BOOL hideThreads = [SPKUtils getBoolPref:@"profile_hide_threads_btn"];
    BOOL hideNotes = [SPKUtils getBoolPref:@"profile_hide_notes_bubble"];
    if (hideThreads || hideNotes)
        sSPKProfileControlsEverApplied = YES;

    UIView *navBar = vc.navigationController.navigationBar;
    if (navBar)
        SPKApplyProfileHeaderControlsInTree(navBar, hideThreads, hideNotes, 0);
    if (!hideThreads && !hideNotes && !sSPKProfileControlsEverApplied)
        return;
    SPKApplyProfileHeaderControlsInTree(vc.view, hideThreads, hideNotes, 0);
}

%group SPKProfileHeaderControlsHooks

%hook SPKProfileNavigationItemsController

- (NSArray *)generateBarButtonItems:(id)items placement:(long long)placement {
    NSArray *result = %orig(items, placement);
    return SPKFilterMuseBarButtonItems(result, YES);
}

- (void)onMuseButtonTapped {
    SPKLog(@"Profile", @"[Sparkle ProfileHeader]: Blocked onMuseButtonTapped");
}

- (void)_onMuseButtonPressed {
    SPKLog(@"Profile", @"[Sparkle ProfileHeader]: Blocked _onMuseButtonPressed");
}

%end

%hook IGProfileViewController
- (void)viewDidLayoutSubviews {
    %orig;
    SPK_PERF_SCOPE(@"ProfileHeaderControls.viewDidLayoutSubviews");
    SPKApplyProfileHeaderControls((UIViewController *)self);
}

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    SPKApplyProfileHeaderControls((UIViewController *)self);
}
%end

%end

extern "C" void SPKInstallProfileHeaderControlsHooksIfNeeded(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class navItemsClass = SPKResolveIGClass(@"_TtC19IGProfileNavigation34IGProfileNavigationItemsController", @"IGProfileNavigationItemsController");
        %init(SPKProfileHeaderControlsHooks, SPKProfileNavigationItemsController = navItemsClass);
    });
}
