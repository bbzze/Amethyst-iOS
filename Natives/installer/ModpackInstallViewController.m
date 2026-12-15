#import "AFNetworking.h"
#import "LauncherNavigationController.h"
#import "ModpackInstallViewController.h"
#import "UIKit+AFNetworking.h"
#import "UIKit+hook.h"
#import "WFWorkflowProgressView.h"
#import "modpack/ModrinthAPI.h"
#import "modpack/CurseForgeAPI.h"
#import "ios_uikit_bridge.h"
#import "utils.h"
#include <dlfcn.h>

@interface ModpackInstallViewController()<UIContextMenuInteractionDelegate>
@property(nonatomic) UISearchController *searchController;
@property(nonatomic) UIMenu *currentMenu;
@property(nonatomic) NSMutableArray *list;
@property(nonatomic) NSMutableDictionary *filters;
@property ModpackAPI *provider;
@property UISegmentedControl *selectorView;
@property NSUInteger generation;
@property BOOL busy, retriedKey;
@end

@implementation ModpackInstallViewController

- (void)viewDidLoad {
    [super viewDidLoad];


    self.searchController = [[UISearchController alloc] initWithSearchResultsController:nil];
    self.searchController.searchResultsUpdater = self;
    self.searchController.obscuresBackgroundDuringPresentation = NO;
    self.navigationItem.searchController = self.searchController;
    self.selectorView = [[UISegmentedControl alloc] initWithItems:@[@"Modrinth", @"CurseForge"]];
    self.selectorView.selectedSegmentIndex = 0;
    [self.selectorView addTarget:self action:@selector(changeProvider) forControlEvents:UIControlEventValueChanged];
    self.navigationItem.titleView = self.selectorView;
    [self changeProvider];
}

- (void)changeProvider {
    if (self.selectorView.selectedSegmentIndex && !CurseForgeAPI.isConfigured) {
        self.selectorView.selectedSegmentIndex = 0;
        [CurseForgeAPI promptForKeyFrom:self completion:^(BOOL saved) {
            if (saved) {
                self.selectorView.selectedSegmentIndex = 1;
                [self changeProvider];
            }
        }];
        return;
    }
    self.retriedKey = NO;
    self.filters = [@{@"isModpack":@YES} mutableCopy];
    self.list = nil;
    [self.tableView reloadData];
    [self updateSearchResults];
}

- (void)loadSearchResultsWithPrevList:(BOOL)prevList {
    NSString *name = self.searchController.searchBar.text ?: @"";
    if (prevList ? self.busy : [self.filters[@"name"] isEqual:name]) return;
    self.filters[@"name"] = name;
    NSDictionary *filters = self.filters.copy;
    NSMutableArray *previous = prevList ? self.list : nil;
    ModpackAPI *provider = self.selectorView.selectedSegmentIndex ? (ModpackAPI *)[CurseForgeAPI new] : [ModrinthAPI new];
    self.provider = provider;
    NSUInteger generation = ++self.generation;
    [self switchToLoadingState];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableArray *results = [provider searchModWithFilters:filters previousPageResult:previous];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self.generation) return;
            [self switchToReadyState];
            if (!results) {
                [self.filters removeObjectForKey:@"name"];
                provider.reachedLastPage = YES;
                if ([provider isKindOfClass:CurseForgeAPI.class] && !self.retriedKey &&
                    (provider.lastHTTPStatus == 401 || provider.lastHTTPStatus == 403 || !CurseForgeAPI.isConfigured)) {
                    self.retriedKey = YES;
                    [CurseForgeAPI promptForKeyFrom:self completion:^(BOOL saved) {
                        if (generation != self.generation) return;
                        if (saved) [self loadSearchResultsWithPrevList:prevList];
                        else {
                            self.selectorView.selectedSegmentIndex = 0;
                            [self changeProvider];
                        }
                    }];
                    return;
                }
                showDialog(localize(@"Error", nil), provider.lastError.localizedDescription ?: localize(@"content.invalid_response", nil));
                return;
            }
            self.retriedKey = NO;
            if (results.count == previous.count) provider.reachedLastPage = YES;
            self.list = results;
            [self.tableView reloadData];
        });
    });
}

- (void)updateSearchResults {
    [self loadSearchResultsWithPrevList:NO];
}

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(updateSearchResults) object:nil];
    [self performSelector:@selector(updateSearchResults) withObject:nil afterDelay:0.5];
}

- (void)actionClose {
    [self.navigationController dismissViewControllerAnimated:YES completion:nil];
}

- (void)switchToLoadingState {
    self.busy = YES;
    UIActivityIndicatorView *indicator = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithCustomView:indicator];
    [indicator startAnimating];
    self.navigationController.modalInPresentation = YES;
    self.tableView.allowsSelection = NO;
}

- (void)switchToReadyState {
    self.busy = NO;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemClose target:self action:@selector(actionClose)];
    self.navigationController.modalInPresentation = NO;
    self.tableView.allowsSelection = YES;
}

#pragma mark UIContextMenu

- (UIContextMenuConfiguration *)contextMenuInteraction:(UIContextMenuInteraction *)interaction configurationForMenuAtLocation:(CGPoint)location
{
    return [UIContextMenuConfiguration configurationWithIdentifier:nil previewProvider:nil actionProvider:^UIMenu * _Nullable(NSArray<UIMenuElement *> * _Nonnull suggestedActions) {
        return self.currentMenu;
    }];
}

- (_UIContextMenuStyle *)_contextMenuInteraction:(UIContextMenuInteraction *)interaction styleForMenuWithConfiguration:(UIContextMenuConfiguration *)configuration
{
    _UIContextMenuStyle *style = [_UIContextMenuStyle defaultStyle];
    style.preferredLayout = 3; // _UIContextMenuLayoutCompactMenu
    return style;
}

#pragma mark UITableViewDataSource

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.list.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"cell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"cell"];
        cell.imageView.contentMode = UIViewContentModeScaleToFill;
        cell.imageView.clipsToBounds = YES;
    }

    NSDictionary *item = self.list[indexPath.row];
    cell.textLabel.text = item[@"title"];
    cell.detailTextLabel.text = item[@"description"];
    UIImage *fallbackImage = [UIImage imageNamed:@"DefaultProfile"];
    [cell.imageView setImageWithURL:[NSURL URLWithString:item[@"imageUrl"]] placeholderImage:fallbackImage];

    if (!self.provider.reachedLastPage && indexPath.row == self.list.count-1) {
        [self loadSearchResultsWithPrevList:YES];
    }

    return cell;
}

- (void)showDetails:(NSDictionary *)details atIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [self.tableView cellForRowAtIndexPath:indexPath];

    __weak typeof(self) weakSelf = self;
    ModpackAPI *provider = self.provider;
    UIImage *icon = cell.imageView.image;
    NSMutableArray<UIAction *> *menuItems = [[NSMutableArray alloc] init];
    [details[@"versionNames"] enumerateObjectsUsingBlock:
    ^(NSString *name, NSUInteger i, BOOL *stop) {
        NSString *nameWithVersion = name;
        NSString *mcVersion = details[@"mcVersionNames"][i];
        if (![name hasSuffix:mcVersion]) {
            nameWithVersion = [NSString stringWithFormat:@"%@ - %@", name, mcVersion];
        }
        [menuItems addObject:[UIAction
            actionWithTitle:nameWithVersion
            image:nil identifier:nil
            handler:^(UIAction *action) {
            ModpackInstallViewController *owner = weakSelf;
            if (provider != owner.provider) return;
            owner.currentMenu = nil;
            [owner.navigationController dismissViewControllerAnimated:YES completion:^{
                if ([provider isKindOfClass:ModrinthAPI.class]) {
                    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"icon.png"];
                    [UIImagePNGRepresentation([icon _imageWithSize:CGSizeMake(40, 40)]) writeToFile:path atomically:YES];
                }
                [provider installModpackFromDetail:details atIndex:i];
            }];
        }]];
    }];

    self.currentMenu = [UIMenu menuWithTitle:@"" children:menuItems];
    UIContextMenuInteraction *interaction = [[UIContextMenuInteraction alloc] initWithDelegate:self];
    cell.detailTextLabel.interactions = @[interaction];
    [interaction _presentMenuAtLocation:CGPointZero];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    NSDictionary *item = self.list[indexPath.row];
    if ([item[@"versionDetailsLoaded"] boolValue]) {
        [self showDetails:item atIndexPath:indexPath];
        return;
    }
    [tableView deselectRowAtIndexPath:indexPath animated:NO];
    [self switchToLoadingState];
    NSUInteger generation = ++self.generation;
    ModpackAPI *provider = self.provider;
    NSMutableDictionary *detail = item.mutableCopy;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [provider loadDetailsOfMod:detail];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self.generation) return;
            [self switchToReadyState];
            if ([detail[@"versionDetailsLoaded"] boolValue]) {
                self.list[indexPath.row] = detail;
                [self showDetails:detail atIndexPath:indexPath];
            } else {
                showDialog(localize(@"Error", nil), self.provider.lastError.localizedDescription);
            }
        });
    });
}

@end
