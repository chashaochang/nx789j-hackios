/*
 * RedwoodCallRecorder.m -- Standalone pure Apple iOS 26 Voice-Memos-style Call Recorder app.
 * Adapts automatically to Light & Dark Mode via InsetGrouped UITableViewController + SF Symbols.
 * Links ONLY public Apple frameworks (ZERO PrivateFrameworks).
 */
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#include <fcntl.h>
#include <spawn.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

#include "rw_callrec_ring.h"
#include "rw_callrec_core.h"

extern char **environ;
static const char *const kRWCallRecCtlPath = "/var/jb/usr/bin/rw-callrecctl";

static NSString *
rwcr_source_zh(NSString *key)
{
	if ([key isEqualToString:@"phone"])    return @"电话";
	if ([key isEqualToString:@"wechat"])   return @"微信";
	if ([key isEqualToString:@"qq"])       return @"QQ";
	if ([key isEqualToString:@"wecom"])    return @"企业微信";
	if ([key isEqualToString:@"dingtalk"]) return @"钉钉";
	if ([key isEqualToString:@"feishu"])   return @"飞书";
	if ([key isEqualToString:@"manual"])   return @"手动录音";
	return @"通话";
}

static NSString *
rwcr_fmt_dur(double sec)
{
	if (!isfinite(sec) || sec < 0.0) sec = 0.0;
	int s = (int)llround(sec);
	int m = s / 60;
	int r = s % 60;
	if (m >= 60) {
		return [NSString stringWithFormat:@"%d:%02d:%02d", m / 60, m % 60, r];
	}
	return [NSString stringWithFormat:@"%02d:%02d", m, r];
}

static NSString *
rwcr_fmt_size(unsigned long long bytes)
{
	if (bytes < 1024ULL) return [NSString stringWithFormat:@"%llu B", bytes];
	if (bytes < 1024ULL * 1024ULL) return [NSString stringWithFormat:@"%.0f KB", (double)bytes / 1024.0];
	return [NSString stringWithFormat:@"%.2f MB", (double)bytes / (1024.0 * 1024.0)];
}

static int
rwcr_spawn_ctl(NSArray<NSString *> *args)
{
	if (access(kRWCallRecCtlPath, X_OK) != 0) {
		return ENOENT;
	}
	NSMutableArray<NSString *> *all = [NSMutableArray arrayWithObject:[NSString stringWithUTF8String:kRWCallRecCtlPath]];
	[all addObjectsFromArray:args];
	char **argv = calloc(all.count + 1, sizeof(char *));
	if (argv == NULL) return ENOMEM;
	for (NSUInteger i = 0; i < all.count; i++) {
		argv[i] = strdup([all[i] UTF8String]);
	}
	pid_t pid = 0;
	int rc = posix_spawn(&pid, kRWCallRecCtlPath, NULL, NULL, argv, environ);
	for (NSUInteger i = 0; i < all.count; i++) free(argv[i]);
	free(argv);
	if (rc == 0 && pid > 0) {
		int st = 0;
		while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
		return WIFEXITED(st) ? WEXITSTATUS(st) : EIO;
	}
	return rc;
}

static void
rwcr_read_live_status(BOOL *shmOnlineOut, BOOL *recOut, BOOL *manOut,
    NSString *__strong *appOut, time_t *startOut)
{
	BOOL shmOk = NO, shmLiveRec = NO, shmManReq = NO;
	BOOL liveRec = NO, liveMan = NO;
	NSString *app = @"";
	time_t stEp = 0;
	int fd = open(RW_CALLREC_SHM_PATH, O_RDONLY);
	if (fd >= 0) {
		struct stat st;
		if (fstat(fd, &st) == 0 && (size_t)st.st_size >= RW_CALLREC_SHM_SIZE) {
			const struct rw_callrec_shm *shm = (const struct rw_callrec_shm *)mmap(
			    NULL, RW_CALLREC_SHM_SIZE, PROT_READ, MAP_SHARED, fd, 0);
			if (shm != MAP_FAILED) {
				if (rw_callrec_shm_valid(shm)) {
					shmOk = YES;
					uint32_t ls = __atomic_load_n(&shm->live_state, __ATOMIC_ACQUIRE);
					uint32_t mr = __atomic_load_n(&shm->manual_req, __ATOMIC_ACQUIRE);
					shmLiveRec = (ls == (uint32_t)RW_FSM_RECORDING);
					shmManReq = (mr == 1u);
				}
				munmap((void *)shm, RW_CALLREC_SHM_SIZE);
			}
		}
		close(fd);
	}
	NSString *liveTxt = [NSString stringWithContentsOfFile:[NSString stringWithUTF8String:RW_CALLREC_LIVE_STATE_PATH]
	                                              encoding:NSUTF8StringEncoding
	                                                 error:nil];
	if (liveTxt.length > 0) {
		for (NSString *line in [liveTxt componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
			NSRange eq = [line rangeOfString:@"="];
			if (eq.location == NSNotFound) continue;
			NSString *k = [line substringToIndex:eq.location];
			NSString *v = [line substringFromIndex:eq.location + 1];
			if ([k isEqualToString:@"recording"]) liveRec = ([v integerValue] != 0);
			else if ([k isEqualToString:@"manual"]) liveMan = ([v integerValue] != 0);
			else if ([k isEqualToString:@"app"]) app = v;
			else if ([k isEqualToString:@"started_epoch"]) stEp = (time_t)[v longLongValue];
		}
	}

	/* Trust SHM atomic flags over potentially stale live.state (rw-callrecd sleeps 2s when idle/disabled). */
	BOOL rec = shmOk ? (shmLiveRec || shmManReq) : liveRec;
	BOOL man = shmOk ? shmManReq : liveMan;
	if (shmOk && shmManReq && !liveRec) {
		app = @"manual";
		if (stEp == 0) stEp = time(NULL);
	} else if (shmOk && !shmLiveRec && !shmManReq) {
		rec = NO;
		man = NO;
		stEp = 0;
	}
	if (shmOnlineOut) *shmOnlineOut = shmOk;
	if (recOut) *recOut = rec;
	if (manOut) *manOut = man;
	if (appOut) *appOut = app;
	if (startOut) *startOut = stEp;
}

@interface RWCallRecItem : NSObject
@property (nonatomic, copy) NSString *fileName;
@property (nonatomic, copy) NSString *fullPath;
@property (nonatomic, copy) NSString *sourceLabel;
@property (nonatomic, copy) NSString *timeLabel;
@property (nonatomic, assign) unsigned long long sizeBytes;
@property (nonatomic, assign) double durationSec;
@property (nonatomic, strong) NSDate *mtime;
@end

@implementation RWCallRecItem
@end

static NSArray<RWCallRecItem *> *
rwcr_scan_recordings(const char *dirPath, NSMutableDictionary<NSString *, NSNumber *> *durCache)
{
	NSFileManager *fm = [NSFileManager defaultManager];
	NSString *dir = [NSString stringWithUTF8String:(dirPath && dirPath[0]) ? dirPath : RW_CALLREC_DEFAULT_DIR];
	NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:dir error:nil];
	if (names.count == 0) return @[];

	NSDateFormatter *df = [[NSDateFormatter alloc] init];
	df.dateFormat = @"MM-dd HH:mm";
	NSMutableArray<RWCallRecItem *> *out = [NSMutableArray array];
	NSMutableSet<NSString *> *seenKeys = [NSMutableSet set];
	for (NSString *name in names) {
		if (![name.lowercaseString hasSuffix:@".m4a"]) continue;
		if (!rw_callrec_is_safe_basename([name UTF8String])) continue;
		NSString *fp = [dir stringByAppendingPathComponent:name];
		NSDictionary *attr = [fm attributesOfItemAtPath:fp error:nil];
		if (!attr) continue;
		RWCallRecItem *it = [[RWCallRecItem alloc] init];
		it.fileName = name;
		it.fullPath = fp;
		it.sizeBytes = [attr[NSFileSize] unsignedLongLongValue];
		it.mtime = attr[NSFileModificationDate] ?: [NSDate distantPast];
		it.timeLabel = [df stringFromDate:it.mtime];
		NSString *stem = [name stringByDeletingPathExtension];
		NSArray<NSString *> *parts = [stem componentsSeparatedByString:@"_"];
		NSString *srcKey = (parts.count >= 3) ? parts[2].lowercaseString : @"voip";
		it.sourceLabel = rwcr_source_zh(srcKey);
		NSString *cacheKey = [NSString stringWithFormat:@"%@|%llu|%.0f", name, it.sizeBytes, [it.mtime timeIntervalSince1970]];
		[seenKeys addObject:cacheKey];
		NSNumber *cachedDur = durCache[cacheKey];
		if (cachedDur != nil) {
			it.durationSec = cachedDur.doubleValue;
		} else {
			AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:fp] options:nil];
			double d = CMTimeGetSeconds(asset.duration);
			it.durationSec = isfinite(d) && d > 0.0 ? d : 0.0;
			if (durCache != nil) durCache[cacheKey] = @(it.durationSec);
		}
		[out addObject:it];
	}
	if (durCache != nil && durCache.count > seenKeys.count) {
		for (NSString *k in [durCache allKeys]) {
			if (![seenKeys containsObject:k]) [durCache removeObjectForKey:k];
		}
	}
	[out sortUsingComparator:^NSComparisonResult(RWCallRecItem *a, RWCallRecItem *b) {
		return [b.mtime compare:a.mtime];
	}];
	return out;
}

/* ---- Native iOS 26 Settings VC ---- */

@interface RWCallRecSettingsVC : UITableViewController
@property (nonatomic, copy) void (^onChanged)(void);
@end

@implementation RWCallRecSettingsVC {
	struct rw_callrec_config _cfg;
	dispatch_queue_t _ioQueue;
}

- (instancetype)initWithConfig:(struct rw_callrec_config)cfg
{
	self = [super initWithStyle:UITableViewStyleInsetGrouped];
	if (self) {
		_cfg = cfg;
		_ioQueue = dispatch_queue_create("com.redwood.callrecorder.settings.io", DISPATCH_QUEUE_SERIAL);
	}
	return self;
}

- (void)viewDidLoad
{
	[super viewDidLoad];
	self.title = @"录音设置";
	self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView
{
	(void)tableView;
	return 2;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
	(void)tableView;
	return (section == 0) ? RW_APP_COUNT : 3;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
	(void)tableView;
	return (section == 0) ? @"自动录音应用" : @"录音参数";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
	(void)tableView;
	if (indexPath.section == 0) {
		static NSString *const kNames[RW_APP_COUNT] = { @"系统电话", @"微信", @"QQ", @"企业微信", @"钉钉", @"飞书" };
		static NSString *const kSyms[RW_APP_COUNT]  = { @"phone.fill", @"message.fill", @"bubble.left.and.bubble.right.fill", @"briefcase.fill", @"bolt.horizontal.circle.fill", @"paperplane.fill" };
		UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
		cell.selectionStyle = UITableViewCellSelectionStyleNone;
		UIListContentConfiguration *cfg = [cell defaultContentConfiguration];
		cfg.image = [UIImage systemImageNamed:kSyms[indexPath.row]];
		cfg.imageProperties.tintColor = [UIColor systemRedColor];
		cfg.text = kNames[indexPath.row];
		cell.contentConfiguration = cfg;
		UISwitch *sw = [[UISwitch alloc] init];
		sw.tag = indexPath.row;
		sw.on = rw_callrec_app_allowed(&_cfg, (enum rw_callrec_app)indexPath.row);
		[sw addTarget:self action:@selector(_appToggled:) forControlEvents:UIControlEventValueChanged];
		cell.accessoryView = sw;
		return cell;
	}

	UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
	cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
	UIListContentConfiguration *cfg = [cell defaultContentConfiguration];
	if (indexPath.row == 0) {
		cfg.text = @"声道模式";
		cfg.secondaryText = (_cfg.stereo != 0) ? @"立体声双轨" : @"单声道混音";
	} else if (indexPath.row == 1) {
		cfg.text = @"自动清理";
		cfg.secondaryText = (_cfg.retention_days == 0) ? @"永久保留" : [NSString stringWithFormat:@"%u 天", _cfg.retention_days];
	} else {
		cfg.text = @"忽略短通话";
		cfg.secondaryText = [NSString stringWithFormat:@"%u 秒", _cfg.min_duration_s];
	}
	cell.contentConfiguration = cfg;
	return cell;
}

- (void)_showError:(NSString *)title code:(int)rc
{
	NSString *msg = (rc == ENOENT)
	    ? @"未找到后台控制工具 /var/jb/usr/bin/rw-callrecctl。"
	    : [NSString stringWithFormat:@"命令执行失败（返回码 %d）。", rc];
	UIAlertController *ac = [UIAlertController alertControllerWithTitle:title message:msg preferredStyle:UIAlertControllerStyleAlert];
	[ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
	[self presentViewController:ac animated:YES completion:nil];
}

- (void)_runAndReload:(NSArray<NSString *> *)args
{
	__weak typeof(self) weakSelf = self;
	dispatch_async(_ioQueue, ^{
		int rc = rwcr_spawn_ctl(args);
		struct rw_callrec_config nextCfg;
		rw_callrec_config_load(&nextCfg, RW_CALLREC_CONF_PATH);
		dispatch_async(dispatch_get_main_queue(), ^{
			__strong typeof(self) ss = weakSelf;
			if (!ss) return;
			ss->_cfg = nextCfg;
			[ss.tableView reloadData];
			if (ss.onChanged) ss.onChanged();
			if (rc != 0) [ss _showError:@"设置失败" code:rc];
		});
	});
}

- (void)_appToggled:(UISwitch *)sw
{
	const char *name = rw_callrec_app_name((enum rw_callrec_app)sw.tag);
	if (name == NULL || name[0] == '\0') return;
	[self _runAndReload:@[@"app", [NSString stringWithUTF8String:name], sw.isOn ? @"1" : @"0"]];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
	[tableView deselectRowAtIndexPath:indexPath animated:YES];
	if (indexPath.section != 1) return;

	UIAlertController *sheet = [UIAlertController alertControllerWithTitle:nil message:nil preferredStyle:UIAlertControllerStyleActionSheet];
	UITableViewCell *cell = [tableView cellForRowAtIndexPath:indexPath];
	sheet.popoverPresentationController.sourceView = cell;
	sheet.popoverPresentationController.sourceRect = cell.bounds;

	if (indexPath.row == 0) {
		sheet.title = @"声道模式";
		[sheet addAction:[UIAlertAction actionWithTitle:@"立体声双轨（左本机/右对方）" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { (void)a; [self _runAndReload:@[@"mode", @"stereo"]]; }]];
		[sheet addAction:[UIAlertAction actionWithTitle:@"单声道混音" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { (void)a; [self _runAndReload:@[@"mode", @"mono"]]; }]];
	} else if (indexPath.row == 1) {
		sheet.title = @"自动清理";
		for (NSNumber *d in @[@7, @30, @90, @0]) {
			NSString *t = d.intValue == 0 ? @"永久保留" : [NSString stringWithFormat:@"%d 天", d.intValue];
			[sheet addAction:[UIAlertAction actionWithTitle:t style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { (void)a; [self _runAndReload:@[@"retention", d.stringValue]]; }]];
		}
	} else {
		sheet.title = @"忽略短通话";
		for (NSNumber *s in @[@3, @5, @10]) {
			NSString *t = [NSString stringWithFormat:@"%d 秒", s.intValue];
			[sheet addAction:[UIAlertAction actionWithTitle:t style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { (void)a; [self _runAndReload:@[@"min-duration", s.stringValue]]; }]];
		}
	}
	[sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
	[self presentViewController:sheet animated:YES completion:nil];
}

@end

/* ---- Main Voice-Memos-style Recordings VC ---- */

@interface RWCallRecMainVC : UIViewController <UITableViewDataSource, UITableViewDelegate, AVAudioPlayerDelegate>
@end

@implementation RWCallRecMainVC {
	UITableView *_table;
	UIRefreshControl *_refresh;
	UIView *_playerDock;
	UILabel *_playerTitleLbl;
	UILabel *_playerTimeLbl;
	UISlider *_playerSlider;
	UIButton *_playBtn;
	UIButton *_shareBtn;

	dispatch_queue_t _ioQueue;
	NSMutableDictionary<NSString *, NSNumber *> *_durCache;
	struct rw_callrec_config _cfg;
	BOOL _shmOnline;
	BOOL _recording;
	BOOL _manualRec;
	BOOL _pendingManual;
	int _stopRefreshTicks;
	NSString *_recApp;
	time_t _recStart;
	NSArray<RWCallRecItem *> *_items;
	AVAudioPlayer *_player;
	RWCallRecItem *_playingItem;
	dispatch_source_t _playTimer;
	dispatch_source_t _liveTimer;
	BOOL _scrubbing;
	BOOL _visible;
}

- (void)viewDidLoad
{
	[super viewDidLoad];
	self.title = @"通话录音";
	self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
	_ioQueue = dispatch_queue_create("com.redwood.callrecorder.main.io", DISPATCH_QUEUE_SERIAL);
	_durCache = [NSMutableDictionary dictionary];
	[[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(_didEnterBackground) name:UIApplicationDidEnterBackgroundNotification object:nil];
	self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
	    initWithImage:[UIImage systemImageNamed:@"gearshape"]
	            style:UIBarButtonItemStylePlain
	           target:self
	           action:@selector(_openSettings)];

	rw_callrec_config_default(&_cfg);
	_items = @[];

	_table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
	_table.translatesAutoresizingMaskIntoConstraints = NO;
	_table.dataSource = self;
	_table.delegate = self;
	[self.view addSubview:_table];

	_refresh = [[UIRefreshControl alloc] init];
	[_refresh addTarget:self action:@selector(_reload) forControlEvents:UIControlEventValueChanged];
	_table.refreshControl = _refresh;

	_playerDock = [[UIView alloc] init];
	_playerDock.translatesAutoresizingMaskIntoConstraints = NO;
	_playerDock.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
	_playerDock.layer.shadowColor = [UIColor blackColor].CGColor;
	_playerDock.layer.shadowOpacity = 0.08f;
	_playerDock.layer.shadowRadius = 10.0;
	_playerDock.layer.shadowOffset = CGSizeMake(0, -2);
	_playerDock.hidden = YES;
	[self.view addSubview:_playerDock];

	UIView *topLine = [[UIView alloc] init];
	topLine.translatesAutoresizingMaskIntoConstraints = NO;
	topLine.backgroundColor = [UIColor separatorColor];
	[_playerDock addSubview:topLine];

	_playBtn = [UIButton buttonWithType:UIButtonTypeSystem];
	_playBtn.translatesAutoresizingMaskIntoConstraints = NO;
	[_playBtn setImage:[UIImage systemImageNamed:@"pause.fill"] forState:UIControlStateNormal];
	_playBtn.tintColor = [UIColor systemRedColor];
	[_playBtn addTarget:self action:@selector(_togglePlay) forControlEvents:UIControlEventTouchUpInside];
	[_playerDock addSubview:_playBtn];

	_shareBtn = [UIButton buttonWithType:UIButtonTypeSystem];
	_shareBtn.translatesAutoresizingMaskIntoConstraints = NO;
	[_shareBtn setImage:[UIImage systemImageNamed:@"square.and.arrow.up"] forState:UIControlStateNormal];
	[_shareBtn addTarget:self action:@selector(_shareCurrent) forControlEvents:UIControlEventTouchUpInside];
	[_playerDock addSubview:_shareBtn];

	_playerTitleLbl = [[UILabel alloc] init];
	_playerTitleLbl.translatesAutoresizingMaskIntoConstraints = NO;
	_playerTitleLbl.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
	_playerTitleLbl.textColor = [UIColor labelColor];
	[_playerDock addSubview:_playerTitleLbl];

	_playerTimeLbl = [[UILabel alloc] init];
	_playerTimeLbl.translatesAutoresizingMaskIntoConstraints = NO;
	_playerTimeLbl.font = [UIFont monospacedDigitSystemFontOfSize:11.0 weight:UIFontWeightRegular];
	_playerTimeLbl.textColor = [UIColor secondaryLabelColor];
	[_playerDock addSubview:_playerTimeLbl];

	_playerSlider = [[UISlider alloc] init];
	_playerSlider.translatesAutoresizingMaskIntoConstraints = NO;
	_playerSlider.minimumTrackTintColor = [UIColor systemRedColor];
	[_playerSlider addTarget:self action:@selector(_scrubDown) forControlEvents:UIControlEventTouchDown];
	[_playerSlider addTarget:self action:@selector(_scrubChange) forControlEvents:UIControlEventValueChanged];
	[_playerSlider addTarget:self action:@selector(_scrubUp) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
	[_playerDock addSubview:_playerSlider];

	[NSLayoutConstraint activateConstraints:@[
		[_table.topAnchor constraintEqualToAnchor:self.view.topAnchor],
		[_table.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
		[_table.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
		[_table.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],

		[_playerDock.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
		[_playerDock.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
		[_playerDock.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
		[topLine.topAnchor constraintEqualToAnchor:_playerDock.topAnchor],
		[topLine.leadingAnchor constraintEqualToAnchor:_playerDock.leadingAnchor],
		[topLine.trailingAnchor constraintEqualToAnchor:_playerDock.trailingAnchor],
		[topLine.heightAnchor constraintEqualToConstant:0.5],

		[_playBtn.leadingAnchor constraintEqualToAnchor:_playerDock.leadingAnchor constant:16],
		[_playBtn.topAnchor constraintEqualToAnchor:_playerDock.topAnchor constant:18],
		[_playBtn.widthAnchor constraintEqualToConstant:36],
		[_playBtn.heightAnchor constraintEqualToConstant:36],

		[_shareBtn.trailingAnchor constraintEqualToAnchor:_playerDock.trailingAnchor constant:-16],
		[_shareBtn.centerYAnchor constraintEqualToAnchor:_playBtn.centerYAnchor],
		[_shareBtn.widthAnchor constraintEqualToConstant:36],
		[_shareBtn.heightAnchor constraintEqualToConstant:36],

		[_playerTitleLbl.leadingAnchor constraintEqualToAnchor:_playBtn.trailingAnchor constant:10],
		[_playerTitleLbl.trailingAnchor constraintLessThanOrEqualToAnchor:_playerTimeLbl.leadingAnchor constant:-8],
		[_playerTitleLbl.topAnchor constraintEqualToAnchor:_playerDock.topAnchor constant:12],

		[_playerTimeLbl.trailingAnchor constraintEqualToAnchor:_shareBtn.leadingAnchor constant:-8],
		[_playerTimeLbl.centerYAnchor constraintEqualToAnchor:_playerTitleLbl.centerYAnchor],

		[_playerSlider.leadingAnchor constraintEqualToAnchor:_playBtn.trailingAnchor constant:10],
		[_playerSlider.trailingAnchor constraintEqualToAnchor:_shareBtn.leadingAnchor constant:-10],
		[_playerSlider.topAnchor constraintEqualToAnchor:_playerTitleLbl.bottomAnchor constant:4],
		[_playerSlider.bottomAnchor constraintEqualToAnchor:_playerDock.safeAreaLayoutGuide.bottomAnchor constant:-12],
	]];

	[self _reload];
}

- (void)dealloc
{
	[[NSNotificationCenter defaultCenter] removeObserver:self];
	[self _stopPlayTimer];
	[self _stopLiveTimer];
}

- (void)_didEnterBackground
{
	[self _stopLiveTimer];
	[self _stopPlayTimer];
}

- (void)_stopLiveTimer
{
	if (_liveTimer != nil) {
		dispatch_source_cancel(_liveTimer);
		_liveTimer = nil;
	}
}

- (void)_stopPlayTimer
{
	if (_playTimer != nil) {
		dispatch_source_cancel(_playTimer);
		_playTimer = nil;
	}
}

- (void)_syncLiveTimer
{
	BOOL need = _visible && (_recording || _pendingManual || _stopRefreshTicks > 0);
	if (!need) {
		[self _stopLiveTimer];
		return;
	}
	if (_liveTimer != nil) return;
	__weak typeof(self) weakSelf = self;
	_liveTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
	dispatch_source_set_timer(_liveTimer,
	    dispatch_time(DISPATCH_TIME_NOW, 1000LL * NSEC_PER_MSEC),
	    1000LL * NSEC_PER_MSEC,
	    150LL * NSEC_PER_MSEC);
	dispatch_source_set_event_handler(_liveTimer, ^{
		__strong typeof(self) ss = weakSelf;
		if (!ss) return;
		if (ss->_stopRefreshTicks > 0) ss->_stopRefreshTicks--;
		[ss _reload];
	});
	dispatch_resume(_liveTimer);
}

- (void)viewWillAppear:(BOOL)animated
{
	[super viewWillAppear:animated];
	_visible = YES;
	[self _reload];
}

- (void)viewWillDisappear:(BOOL)animated
{
	[super viewWillDisappear:animated];
	_visible = NO;
	[self _stopLiveTimer];
	[self _stopPlayTimer];
}

- (void)_showError:(NSString *)title code:(int)rc
{
	NSString *msg = (rc == ENOENT)
	    ? @"未找到后台控制工具 /var/jb/usr/bin/rw-callrecctl。"
	    : [NSString stringWithFormat:@"命令执行失败（返回码 %d）。", rc];
	UIAlertController *ac = [UIAlertController alertControllerWithTitle:title message:msg preferredStyle:UIAlertControllerStyleAlert];
	[ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
	[self presentViewController:ac animated:YES completion:nil];
}

- (void)_reload
{
	__weak typeof(self) weakSelf = self;
	dispatch_async(_ioQueue, ^{
		__strong typeof(self) ss0 = weakSelf;
		if (!ss0) return;
		struct rw_callrec_config c;
		rw_callrec_config_load(&c, RW_CALLREC_CONF_PATH);
		BOOL shmOk = NO, rec = NO, man = NO;
		NSString *app = @"";
		time_t stEp = 0;
		rwcr_read_live_status(&shmOk, &rec, &man, &app, &stEp);
		NSArray<RWCallRecItem *> *list = rwcr_scan_recordings(c.output_dir, ss0->_durCache);
		dispatch_async(dispatch_get_main_queue(), ^{
			__strong typeof(self) ss = weakSelf;
			if (!ss) return;
			ss->_cfg = c;
			ss->_shmOnline = shmOk;
			ss->_recording = rec;
			ss->_manualRec = man;
			ss->_pendingManual = (man && !rec);
			if (rec && app.length > 0) ss->_recApp = app;
			else if (!rec) ss->_recApp = @"";
			if (rec && ss->_recStart == 0) ss->_recStart = (stEp > 0) ? stEp : time(NULL);
			else if (!rec) ss->_recStart = 0;
			else if (stEp > 0) ss->_recStart = stEp;
			ss->_items = list;
			[ss->_table reloadData];
			if (ss->_refresh.isRefreshing) [ss->_refresh endRefreshing];
			[ss _syncLiveTimer];
		});
	});
}

- (void)_openSettings
{
	RWCallRecSettingsVC *vc = [[RWCallRecSettingsVC alloc] initWithConfig:_cfg];
	__weak typeof(self) weakSelf = self;
	vc.onChanged = ^{
		[weakSelf _reload];
	};
	[self.navigationController pushViewController:vc animated:YES];
}

- (void)_masterChanged:(UISwitch *)sw
{
	BOOL on = sw.isOn;
	NSArray<NSString *> *args = @[on ? @"enable" : @"disable"];
	__weak typeof(self) weakSelf = self;
	dispatch_async(_ioQueue, ^{
		int rc = rwcr_spawn_ctl(args);
		dispatch_async(dispatch_get_main_queue(), ^{
			__strong typeof(self) ss = weakSelf;
			if (!ss) return;
			if (rc != 0) [ss _showError:@"开关切换失败" code:rc];
			[ss _reload];
		});
	});
}

- (void)_toggleManual
{
	if (!_shmOnline) {
		UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"后台录音服务未就绪"
		                                                            message:@"未检测到 /private/var/tmp/rw_callrec_shm.bin，请确认 rw-callrecd 正在运行。"
		                                                     preferredStyle:UIAlertControllerStyleAlert];
		[ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
		[self presentViewController:ac animated:YES completion:nil];
		return;
	}
	BOOL starting = !_manualRec;
	NSString *cmd = starting ? @"manual-start" : @"manual-stop";
	if (starting) {
		_pendingManual = YES;
		_manualRec = YES;
		_recording = YES;
		_recApp = @"manual";
		_recStart = time(NULL);
		_stopRefreshTicks = 0;
	} else {
		_pendingManual = NO;
		_manualRec = NO;
		_recording = NO;
		_stopRefreshTicks = 4; /* poll 4s for finalized .m4a.tmp -> .m4a rename */
	}
	[_table reloadSections:[NSIndexSet indexSetWithIndex:0] withRowAnimation:UITableViewRowAnimationNone];
	[self _syncLiveTimer];
	__weak typeof(self) weakSelf = self;
	dispatch_async(_ioQueue, ^{
		int rc = rwcr_spawn_ctl(@[cmd]);
		dispatch_async(dispatch_get_main_queue(), ^{
			__strong typeof(self) ss = weakSelf;
			if (!ss) return;
			if (rc != 0) {
				[ss _showError:starting ? @"启动手动录音失败" : @"停止手动录音失败" code:rc];
			}
			[ss _reload];
		});
	});
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView
{
	(void)tableView;
	return 2;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
	(void)tableView;
	if (section == 0) return 2;
	return MAX(1, (NSInteger)_items.count);
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
	(void)tableView;
	return (section == 0) ? @"状态" : [NSString stringWithFormat:@"录音记录（%lu）", (unsigned long)_items.count];
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
	(void)tableView;
	if (section == 0) {
		return @"双向双声道 AAC-LC 48 kHz（左声道本机 / 右声道对方），请遵守当地通话录音法规。";
	}
	return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
	(void)tableView;
	if (indexPath.section == 0) {
		if (indexPath.row == 0) {
			UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
			cell.selectionStyle = UITableViewCellSelectionStyleNone;
			UIListContentConfiguration *cfg = [cell defaultContentConfiguration];
			cfg.text = @"自动通话录音";
			if (_recording) {
				int el = (int)MAX(0, time(NULL) - _recStart);
				cfg.secondaryText = [NSString stringWithFormat:@"正在录音 · %@ %@", rwcr_source_zh(_recApp), rwcr_fmt_dur(el)];
				cfg.secondaryTextProperties.color = [UIColor systemRedColor];
			} else {
				cfg.secondaryText = _cfg.enabled ? (_shmOnline ? @"待命中" : @"后台服务未就绪") : @"已关闭";
				cfg.secondaryTextProperties.color = [UIColor secondaryLabelColor];
			}
			cell.contentConfiguration = cfg;
			UISwitch *sw = [[UISwitch alloc] init];
			sw.on = (_cfg.enabled != 0);
			[sw addTarget:self action:@selector(_masterChanged:) forControlEvents:UIControlEventValueChanged];
			cell.accessoryView = sw;
			return cell;
		}
		UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
		UIListContentConfiguration *cfg = [cell defaultContentConfiguration];
		cfg.image = [UIImage systemImageNamed:_manualRec ? @"stop.circle.fill" : @"record.circle.fill"];
		UIColor *tint = _shmOnline ? [UIColor systemRedColor] : [UIColor secondaryLabelColor];
		cfg.imageProperties.tintColor = tint;
		cfg.text = _manualRec ? @"停止手动录音" : @"开始手动录音";
		cfg.textProperties.color = tint;
		cell.contentConfiguration = cfg;
		return cell;
	}

	if (_items.count == 0) {
		UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
		cell.selectionStyle = UITableViewCellSelectionStyleNone;
		UIListContentConfiguration *cfg = [cell defaultContentConfiguration];
		cfg.text = @"暂无录音记录";
		cfg.textProperties.color = [UIColor secondaryLabelColor];
		cfg.textProperties.alignment = UIListContentTextAlignmentCenter;
		cell.contentConfiguration = cfg;
		return cell;
	}

	RWCallRecItem *it = _items[(NSUInteger)indexPath.row];
	UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
	UIListContentConfiguration *cfg = [cell defaultContentConfiguration];
	cfg.image = [UIImage systemImageNamed:([_playingItem.fullPath isEqualToString:it.fullPath]) ? @"waveform.circle.fill" : @"waveform"];
	cfg.imageProperties.tintColor = [UIColor systemRedColor];
	cfg.text = [NSString stringWithFormat:@"%@ · %@", it.sourceLabel, it.timeLabel];
	cfg.secondaryText = [NSString stringWithFormat:@"%@  ·  %@", rwcr_fmt_dur(it.durationSec), rwcr_fmt_size(it.sizeBytes)];
	cell.contentConfiguration = cfg;
	cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
	return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
	[tableView deselectRowAtIndexPath:indexPath animated:YES];
	if (indexPath.section == 0 && indexPath.row == 1) {
		[self _toggleManual];
		return;
	}
	if (indexPath.section == 1 && _items.count > 0) {
		[self _playItem:_items[(NSUInteger)indexPath.row]];
	}
}

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath
{
	(void)tableView;
	return (indexPath.section == 1 && _items.count > 0);
}

- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)style forRowAtIndexPath:(NSIndexPath *)indexPath
{
	(void)tableView;
	if (style != UITableViewCellEditingStyleDelete || indexPath.section != 1 || _items.count == 0) return;
	NSUInteger idx = (NSUInteger)indexPath.row;
	if (idx >= _items.count) return;
	RWCallRecItem *it = _items[idx];
	if ([_playingItem.fullPath isEqualToString:it.fullPath]) {
		[self _stopPlayback];
	}
	NSMutableArray<RWCallRecItem *> *next = [_items mutableCopy];
	[next removeObjectAtIndex:idx];
	_items = next;
	[_table reloadSections:[NSIndexSet indexSetWithIndex:1] withRowAnimation:UITableViewRowAnimationAutomatic];
	NSString *fn = it.fileName;
	__weak typeof(self) weakSelf = self;
	dispatch_async(_ioQueue, ^{
		int rc = rwcr_spawn_ctl(@[@"delete", fn]);
		dispatch_async(dispatch_get_main_queue(), ^{
			__strong typeof(self) ss = weakSelf;
			if (!ss) return;
			if (rc != 0) [ss _showError:@"删除录音失败" code:rc];
			[ss _reload];
		});
	});
}

- (void)_playItem:(RWCallRecItem *)it
{
	[self _stopPlayback];
	NSError *err = nil;
	AVAudioSession *sess = [AVAudioSession sharedInstance];
	[sess setCategory:AVAudioSessionCategoryPlayback error:&err];
	[sess setActive:YES error:&err];
	err = nil;
	AVAudioPlayer *p = [[AVAudioPlayer alloc] initWithContentsOfURL:[NSURL fileURLWithPath:it.fullPath] error:&err];
	if (!p || err) return;
	p.delegate = self;
	[p prepareToPlay];
	[p play];
	_player = p;
	_playingItem = it;
	_playerDock.hidden = NO;
	_table.contentInset = UIEdgeInsetsMake(0, 0, 110, 0);
	_playerTitleLbl.text = [NSString stringWithFormat:@"%@ · %@", it.sourceLabel, it.timeLabel];
	_playerSlider.maximumValue = (float)MAX(0.1, p.duration);
	_playerSlider.value = 0.0f;
	_playerTimeLbl.text = [NSString stringWithFormat:@"00:00 / %@", rwcr_fmt_dur(p.duration)];
	[_playBtn setImage:[UIImage systemImageNamed:@"pause.fill"] forState:UIControlStateNormal];
	__weak typeof(self) weakSelf = self;
	_playTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
	dispatch_source_set_timer(_playTimer,
	    dispatch_time(DISPATCH_TIME_NOW, 200LL * NSEC_PER_MSEC),
	    200LL * NSEC_PER_MSEC,
	    40LL * NSEC_PER_MSEC);
	dispatch_source_set_event_handler(_playTimer, ^{
		__strong typeof(self) ss = weakSelf;
		if (ss) [ss _tickPlay];
	});
	dispatch_resume(_playTimer);
	[_table reloadSections:[NSIndexSet indexSetWithIndex:1] withRowAnimation:UITableViewRowAnimationNone];
}

- (void)_stopPlayback
{
	[self _stopPlayTimer];
	[_player stop];
	_player = nil;
	_playingItem = nil;
	_playerDock.hidden = YES;
	_table.contentInset = UIEdgeInsetsZero;
}

- (void)_tickPlay
{
	if (!_player || _scrubbing) return;
	_playerSlider.value = (float)_player.currentTime;
	_playerTimeLbl.text = [NSString stringWithFormat:@"%@ / %@", rwcr_fmt_dur(_player.currentTime), rwcr_fmt_dur(_player.duration)];
}

- (void)_togglePlay
{
	if (!_player) return;
	if (_player.isPlaying) {
		[_player pause];
		[_playBtn setImage:[UIImage systemImageNamed:@"play.fill"] forState:UIControlStateNormal];
	} else {
		[_player play];
		[_playBtn setImage:[UIImage systemImageNamed:@"pause.fill"] forState:UIControlStateNormal];
	}
}

- (void)_scrubDown { _scrubbing = YES; }
- (void)_scrubChange { _playerTimeLbl.text = [NSString stringWithFormat:@"%@ / %@", rwcr_fmt_dur(_playerSlider.value), rwcr_fmt_dur(_player.duration)]; }
- (void)_scrubUp { if (_player) _player.currentTime = _playerSlider.value; _scrubbing = NO; }

- (void)_shareCurrent
{
	if (!_playingItem) return;
	NSURL *u = [NSURL fileURLWithPath:_playingItem.fullPath];
	UIActivityViewController *avc = [[UIActivityViewController alloc] initWithActivityItems:@[u] applicationActivities:nil];
	avc.popoverPresentationController.sourceView = _shareBtn;
	[self presentViewController:avc animated:YES completion:nil];
}

- (void)audioPlayerDidFinishPlaying:(AVAudioPlayer *)player successfully:(BOOL)flag
{
	(void)player; (void)flag;
	if (_player != nil) {
		_player.currentTime = 0.0;
		_playerTimeLbl.text = [NSString stringWithFormat:@"00:00 / %@", rwcr_fmt_dur(_player.duration)];
	}
	[_playBtn setImage:[UIImage systemImageNamed:@"play.fill"] forState:UIControlStateNormal];
	_playerSlider.value = 0.0f;
}

@end

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property (strong, nonatomic) UIWindow *window;
@end

@implementation AppDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)opts
{
	(void)application; (void)opts;
	self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
	UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:[[RWCallRecMainVC alloc] init]];
	nav.navigationBar.prefersLargeTitles = YES;
	self.window.rootViewController = nav;
	[self.window makeKeyAndVisible];
	return YES;
}
@end

int main(int argc, char *argv[])
{
	@autoreleasepool {
		return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class]));
	}
}
