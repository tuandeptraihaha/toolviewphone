// ios-tweak/src/app/ViewController.m
#import "ViewController.h"
#import "PVAppServer.h"
#import <Photos/Photos.h>
#import <ReplayKit/ReplayKit.h>
#import <AVKit/AVKit.h>
#import <ifaddrs.h>
#import <arpa/inet.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <unistd.h>

@interface ViewController () <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UILabel *ipLabel;
@property (nonatomic, strong) UILabel *photosLabel;
@property (nonatomic, strong) UILabel *listHeaderLabel;
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) RPSystemBroadcastPickerView *broadcastPicker;
@property (nonatomic, strong) NSArray<NSString *> *videoFiles;
@property (nonatomic, copy) NSString *activeVideoDir;
@property (nonatomic, strong) PVAppServer *appServer;
@property (nonatomic, strong) NSTimer *pollTimer;
@end

@implementation ViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"PhoneView Connect";
    self.view.backgroundColor = [UIColor colorWithRed:0.07 green:0.08 blue:0.11 alpha:1.0];
    [UIApplication sharedApplication].idleTimerDisabled = YES;

    self.appServer = [PVAppServer new];
    __weak typeof(self) weakSelf = self;
    self.appServer.onEvent = ^{
        [weakSelf refreshState];
    };

    [self setupUI];
    [self refreshState];
    self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:3.0 target:self selector:@selector(refreshState) userInfo:nil repeats:YES];
}

- (void)dealloc {
    [self.pollTimer invalidate];
}

- (void)setupUI {
    UIView *card = [UIView new];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.backgroundColor = [UIColor colorWithRed:0.12 green:0.14 blue:0.19 alpha:1.0];
    card.layer.cornerRadius = 14;
    [self.view addSubview:card];

    self.statusLabel = [UILabel new];
    self.statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.statusLabel.font = [UIFont boldSystemFontOfSize:16];
    self.statusLabel.textColor = [UIColor whiteColor];
    self.statusLabel.numberOfLines = 0;
    self.statusLabel.adjustsFontSizeToFitWidth = YES;
    self.statusLabel.minimumScaleFactor = 0.75;
    [card addSubview:self.statusLabel];

    self.ipLabel = [UILabel new];
    self.ipLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.ipLabel.font = [UIFont monospacedSystemFontOfSize:14 weight:UIFontWeightMedium];
    self.ipLabel.textColor = [UIColor colorWithRed:0.45 green:0.78 blue:1.0 alpha:1.0];
    self.ipLabel.numberOfLines = 0;
    [card addSubview:self.ipLabel];

    self.photosLabel = [UILabel new];
    self.photosLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.photosLabel.font = [UIFont systemFontOfSize:13];
    self.photosLabel.textColor = [UIColor lightGrayColor];
    [card addSubview:self.photosLabel];

    UIButton *permBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    permBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [permBtn setTitle:@"Grant Photos Access" forState:UIControlStateNormal];
    permBtn.backgroundColor = [UIColor colorWithRed:0.16 green:0.45 blue:0.95 alpha:1.0];
    [permBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    permBtn.layer.cornerRadius = 10;
    permBtn.titleLabel.font = [UIFont boldSystemFontOfSize:14];
    [permBtn addTarget:self action:@selector(requestPhotosPerm) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:permBtn];

    UIView *bcRow = [UIView new];
    bcRow.translatesAutoresizingMaskIntoConstraints = NO;
    bcRow.backgroundColor = [UIColor colorWithRed:0.09 green:0.55 blue:0.42 alpha:1.0];
    bcRow.layer.cornerRadius = 10;
    [card addSubview:bcRow];

    UILabel *bcLabel = [UILabel new];
    bcLabel.translatesAutoresizingMaskIntoConstraints = NO;
    bcLabel.text = @"Share Full Screen (Ngoài App / ReplayKit)";
    bcLabel.textColor = [UIColor whiteColor];
    bcLabel.font = [UIFont boldSystemFontOfSize:13];
    bcLabel.userInteractionEnabled = NO;
    [bcRow addSubview:bcLabel];

    self.broadcastPicker = [[RPSystemBroadcastPickerView alloc] initWithFrame:CGRectMake(0, 0, 320, 40)];
    self.broadcastPicker.translatesAutoresizingMaskIntoConstraints = NO;
    self.broadcastPicker.preferredExtension = @"com.phoneview.app.broadcast";
    self.broadcastPicker.showsMicrophoneButton = NO;
    for (UIView *sub in self.broadcastPicker.subviews) {
        if ([sub isKindOfClass:[UIButton class]]) {
            UIButton *b = (UIButton *)sub;
            b.tintColor = [UIColor whiteColor];
        }
    }
    [bcRow addSubview:self.broadcastPicker];

    UILabel *listHeader = [UILabel new];
    listHeader.translatesAutoresizingMaskIntoConstraints = NO;
    listHeader.text = @"Saved Videos (App Sandbox / Photos)";
    listHeader.font = [UIFont boldSystemFontOfSize:14];
    listHeader.textColor = [UIColor lightGrayColor];
    self.listHeaderLabel = listHeader;
    [self.view addSubview:listHeader];

    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    self.tableView.translatesAutoresizingMaskIntoConstraints = NO;
    self.tableView.backgroundColor = [UIColor clearColor];
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    [self.view addSubview:self.tableView];

    UILayoutGuide *g = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [card.topAnchor constraintEqualToAnchor:g.topAnchor constant:16],
        [card.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:16],
        [card.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-16],

        [self.statusLabel.topAnchor constraintEqualToAnchor:card.topAnchor constant:16],
        [self.statusLabel.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16],
        [self.statusLabel.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16],

        [self.ipLabel.topAnchor constraintEqualToAnchor:self.statusLabel.bottomAnchor constant:8],
        [self.ipLabel.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16],
        [self.ipLabel.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16],

        [self.photosLabel.topAnchor constraintEqualToAnchor:self.ipLabel.bottomAnchor constant:8],
        [self.photosLabel.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16],
        [self.photosLabel.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16],

        [permBtn.topAnchor constraintEqualToAnchor:self.photosLabel.bottomAnchor constant:12],
        [permBtn.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16],
        [permBtn.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16],
        [permBtn.heightAnchor constraintEqualToConstant:40],

        [bcRow.topAnchor constraintEqualToAnchor:permBtn.bottomAnchor constant:10],
        [bcRow.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16],
        [bcRow.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16],
        [bcRow.heightAnchor constraintEqualToConstant:42],
        [bcRow.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-16],

        [bcLabel.leadingAnchor constraintEqualToAnchor:bcRow.leadingAnchor constant:14],
        [bcLabel.centerYAnchor constraintEqualToAnchor:bcRow.centerYAnchor],
        [bcLabel.trailingAnchor constraintLessThanOrEqualToAnchor:bcRow.trailingAnchor constant:-48],

        [self.broadcastPicker.topAnchor constraintEqualToAnchor:bcRow.topAnchor],
        [self.broadcastPicker.bottomAnchor constraintEqualToAnchor:bcRow.bottomAnchor],
        [self.broadcastPicker.leadingAnchor constraintEqualToAnchor:bcRow.leadingAnchor],
        [self.broadcastPicker.trailingAnchor constraintEqualToAnchor:bcRow.trailingAnchor],

        [listHeader.topAnchor constraintEqualToAnchor:card.bottomAnchor constant:18],
        [listHeader.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:18],

        [self.tableView.topAnchor constraintEqualToAnchor:listHeader.bottomAnchor constant:8],
        [self.tableView.leadingAnchor constraintEqualToAnchor:g.leadingAnchor],
        [self.tableView.trailingAnchor constraintEqualToAnchor:g.trailingAnchor],
        [self.tableView.bottomAnchor constraintEqualToAnchor:g.bottomAnchor]
    ]];
}

- (NSString *)wifiIPAddress {
    NSString *address = @"Not connected to Wi-Fi";
    struct ifaddrs *interfaces = NULL;
    if (getifaddrs(&interfaces) == 0) {
        for (struct ifaddrs *cur = interfaces; cur != NULL; cur = cur->ifa_next) {
            if (cur->ifa_addr && cur->ifa_addr->sa_family == AF_INET) {
                if (strcmp(cur->ifa_name, "en0") == 0) {
                    char str[INET_ADDRSTRLEN];
                    inet_ntop(AF_INET, &((struct sockaddr_in *)cur->ifa_addr)->sin_addr, str, INET_ADDRSTRLEN);
                    address = [NSString stringWithUTF8String:str];
                    break;
                }
            }
        }
        freeifaddrs(interfaces);
    }
    return address;
}

- (BOOL)isDaemonAlive {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return NO;
    struct timeval tv = { .tv_sec = 0, .tv_usec = 200000 };
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(27183);
    addr.sin_addr.s_addr = inet_addr("127.0.0.1");
    BOOL ok = (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) == 0);
    close(fd);
    return ok;
}

- (void)refreshState {
    BOOL daemonAlive = NO;
    if (self.appServer.running) {
        // Keep in-app ESign server running; never probe 127.0.0.1:27183 against ourselves!
        NSString *bcStr = self.appServer.broadcastActive ? @" • Full Screen LIVE" : @"";
        self.statusLabel.text = [NSString stringWithFormat:@"ESign Mode: ONLINE (%ld connected%@)", (long)self.appServer.connectedClients, bcStr];
        self.statusLabel.textColor = [UIColor colorWithRed:0.38 green:0.75 blue:1.0 alpha:1.0];
    } else {
        daemonAlive = [self isDaemonAlive];
        if (daemonAlive) {
            self.statusLabel.text = @"RootHide Daemon: ONLINE (Port 27183)";
            self.statusLabel.textColor = [UIColor colorWithRed:0.3 green:0.9 blue:0.5 alpha:1.0];
        } else if ([self.appServer startOnPort:27183]) {
            self.statusLabel.text = [NSString stringWithFormat:@"ESign Mode: ONLINE (%ld connected)", (long)self.appServer.connectedClients];
            self.statusLabel.textColor = [UIColor colorWithRed:0.38 green:0.75 blue:1.0 alpha:1.0];
        } else {
            NSString *err = self.appServer.lastError.length ? self.appServer.lastError : @"Check Local Network permission";
            self.statusLabel.text = [NSString stringWithFormat:@"Service OFFLINE: %@", err];
            self.statusLabel.textColor = [UIColor colorWithRed:1.0 green:0.4 blue:0.4 alpha:1.0];
        }
    }

    UIScreen *scr = [UIScreen mainScreen];
    self.ipLabel.text = [NSString stringWithFormat:@"Wi-Fi: %@:27183\nDisplay: %dx%d (@%.0fx Super Retina)\nUSB: Plug Lightning/USB-C cable to PC",
                         [self wifiIPAddress],
                         (int)scr.nativeBounds.size.width, (int)scr.nativeBounds.size.height, scr.scale];

    PHAuthorizationStatus st = [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelAddOnly];
    NSString *stStr = (st == PHAuthorizationStatusAuthorized || st == PHAuthorizationStatusLimited) ? @"Authorized" : @"Not Authorized";
    self.photosLabel.text = [NSString stringWithFormat:@"Photos Camera Roll Access: %@", stStr];

    NSString *dcimDir = @"/var/mobile/Media/DCIM/PhoneView";
    BOOL useDCIM = daemonAlive && [[NSFileManager defaultManager] isReadableFileAtPath:dcimDir];
    self.listHeaderLabel.text = useDCIM ? @"Received Videos (DCIM/PhoneView)" : @"Saved Videos (Documents / Photos)";
    self.activeVideoDir = useDCIM ? dcimDir : self.appServer.localStagingDir;
    NSArray *items = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:self.activeVideoDir error:nil] ?: @[];
    self.videoFiles = [[items sortedArrayUsingSelector:@selector(compare:)] reverseObjectEnumerator].allObjects;
    [self.tableView reloadData];
}

- (void)requestPhotosPerm {
    [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly handler:^(PHAuthorizationStatus status) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self refreshState];
        });
    }];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.videoFiles.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"cell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"cell"];
        cell.backgroundColor = [UIColor clearColor];
        cell.textLabel.textColor = [UIColor whiteColor];
        cell.detailTextLabel.textColor = [UIColor lightGrayColor];
    }
    NSString *name = self.videoFiles[indexPath.row];
    cell.textLabel.text = name;
    cell.detailTextLabel.text = @"Tap to preview";
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSString *dir = self.activeVideoDir ?: self.appServer.localStagingDir;
    NSString *path = [dir stringByAppendingPathComponent:self.videoFiles[indexPath.row]];
    AVPlayer *player = [AVPlayer playerWithURL:[NSURL fileURLWithPath:path]];
    AVPlayerViewController *vc = [AVPlayerViewController new];
    vc.player = player;
    [self presentViewController:vc animated:YES completion:^{
        [player play];
    }];
}

@end
