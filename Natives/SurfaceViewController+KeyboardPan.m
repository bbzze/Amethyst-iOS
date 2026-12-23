#import "SurfaceViewController.h"
#import "LauncherPreferences.h"
#import "MinecraftOptionUtils.h"
#import "sdl3_hook.h"
#import "utils.h"

static CGFloat keyboardOverlap, lastSample, cursorAtOpen;
static BOOL showingChat;
static NSTimer *panTimer;

// Turns a key from options.txt into a GLFW keycode, 0 if unknown
static int keycodeFromOption(NSString *value) {
    NSString *name = [value componentsSeparatedByString:@":"].firstObject;
    if (name.length == 0) return 0;

    // Minecraft 1.12 and older save numbers instead of names
    int number = name.intValue;
    if (number == 53) return '/';
    NSArray *rows = @[@"QWERTYUIOP", @"ASDFGHJKL", @"ZXCVBNM"];
    int starts[] = {16, 30, 44};
    for (int i = 0; i < 3; i++) {
        int index = number - starts[i];
        if (index >= 0 && index < (int)[rows[i] length]) return [rows[i] characterAtIndex:index];
    }

    name = [name stringByReplacingOccurrencesOfString:@"key.keyboard." withString:@""];
    if (name.length == 1) return toupper([name characterAtIndex:0]);
    NSDictionary *named = @{@"slash": @47, @"period": @46, @"comma": @44, @"semicolon": @59,
        @"apostrophe": @39, @"minus": @45, @"equal": @61, @"left.bracket": @91, @"right.bracket": @93,
        @"backslash": @92, @"grave.accent": @96, @"enter": @257, @"tab": @258};
    return [named[name] intValue];
}

static BOOL isChatKey(int key) {
    if (key == 0) return NO;
    // Read the file every time, since keys can be changed while playing
    NSString *path = MinecraftOptionUtils.sharedInstance.optionsPath;
    NSString *options = path ? [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil] : nil;
    int chat = 'T', command = '/';
    for (NSString *line in [options componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        if ([line hasPrefix:@"key_key.chat:"]) {
            chat = keycodeFromOption([line substringFromIndex:13]);
        } else if ([line hasPrefix:@"key_key.command:"]) {
            command = keycodeFromOption([line substringFromIndex:16]);
        }
    }
    return key == chat || key == command;
}

@implementation SurfaceViewController(KeyboardPan)

- (void)initCategory_KeyboardPan {
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(keyboardFrameChanged:) name:UIKeyboardWillChangeFrameNotification object:nil];
    [center addObserver:self selector:@selector(keyboardHidden:) name:UIKeyboardWillHideNotification object:nil];
}

- (void)keyboardFrameChanged:(NSNotification *)note {
    // SDL versions already pan by themselves
    if (AmethystSDL3InputActive()) return;

    CGRect screenFrame = [note.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    CGRect frame = [self.view convertRect:screenFrame fromCoordinateSpace:self.view.window.screen.coordinateSpace];
    // A floating keyboard can be dragged out of the way, so only pan for a docked one
    BOOL docked = CGRectGetMaxY(frame) >= CGRectGetMaxY(self.view.bounds) - 1;
    keyboardOverlap = docked ? MAX(0, CGRectGetMaxY(self.view.bounds) - CGRectGetMinY(frame)) : 0;

    if (!panTimer) {
        showingChat = getPrefBool(@"control.keyboard_pan_chat") && !isGrabbing && isChatKey(lastGameKey);
        cursorAtOpen = lastSample = menuCursorY;
        panTimer = [NSTimer scheduledTimerWithTimeInterval:0.2 target:self selector:@selector(panTick) userInfo:nil repeats:YES];
    }
    [self applyKeyboardPan];
}

- (void)keyboardHidden:(NSNotification *)note {
    [panTimer invalidate];
    panTimer = nil;
    keyboardOverlap = 0;
    [self applyKeyboardPan];
}

- (void)panTick {
    // Wait until the cursor stops, so the screen doesn't slide mid-drag
    BOOL settled = fabs(menuCursorY - lastSample) < 0.005;
    lastSample = menuCursorY;
    if (settled) [self applyKeyboardPan];
}

- (void)applyKeyboardPan {
    CGFloat shift = 0;
    // The game is not under the keyboard when it is on an external display
    if (keyboardOverlap > 0 && !isGrabbing && self.surfaceView.window == self.view.window) {
        if (fabs(menuCursorY - cursorAtOpen) > 0.02) showingChat = NO;

        CGFloat focus = -1;
        if (showingChat) {
            focus = 1;
        } else if (getPrefBool(@"control.keyboard_pan")) {
            focus = MIN(MAX(menuCursorY, 0), 1);
        }
        if (focus >= 0) {
            CGFloat y = self.surfaceView.frame.origin.y + focus * self.surfaceView.frame.size.height;
            CGFloat visible = self.view.bounds.size.height - keyboardOverlap;
            // Stay put while the cursor is still visible
            shift = MIN(-self.touchView.transform.ty, keyboardOverlap);
            if (y - shift > visible - 40) {
                shift = y - visible + 40;
            } else if (y < shift) {
                shift = y - 40;
            }
            shift = MIN(MAX(shift, 0), keyboardOverlap);
        }
    }

    CGAffineTransform target = CGAffineTransformMakeTranslation(0, -shift);
    if (CGAffineTransformEqualToTransform(self.touchView.transform, target)) return;
    [UIView animateWithDuration:0.25 delay:0 options:UIViewAnimationOptionAllowUserInteraction animations:^{
        self.touchView.transform = target;
    } completion:nil];
}

@end
