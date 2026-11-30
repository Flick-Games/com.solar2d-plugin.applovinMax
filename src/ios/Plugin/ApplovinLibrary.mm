//----------------------------------------------------------------------------
// ApplovinLibrary.mm
//
// Copyright (c) 2021 Solar2D All rights reserved.
//----------------------------------------------------------------------------

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

#import "CoronaRuntime.h"
#import "CoronaAssert.h"
#import "CoronaEvent.h"
#import "CoronaLua.h"
#import "CoronaLuaIOS.h"
#import "CoronaLibrary.h"

#import "ApplovinLibrary.h"
#import <ApplovinSDK/ALAdSize.h>
#import <AppLovinSDK/AppLovinSDK.h>
#import <AppTrackingTransparency/ATTrackingManager.h>

// some macros to make life easier, and code more readable
#define UTF8StringWithFormat(format, ...) [[NSString stringWithFormat:format, ##__VA_ARGS__] UTF8String]
#define MsgFormat(format, ...) [NSString stringWithFormat:format, ##__VA_ARGS__]
#define UTF8IsEqual(utf8str1, utf8str2) (strcmp(utf8str1, utf8str2) == 0)

// ----------------------------------------------------------------------------
// Plugin Constants
// ----------------------------------------------------------------------------

#define PLUGIN_NAME        "plugin.applovinMax"
#define PLUGIN_VERSION     "1.4.1"
#define PLUGIN_SDK_VERSION [ALSdk version]
#define PLUGIN_PATCH       "games.flick per-unit fullscreen + extraParameters, no plugin reloads 2026-11-30"

static const char EVENT_NAME[]    = "adsRequest";
static const char PROVIDER_NAME[] = "applovinMax";

// ad types
static const char TYPE_BANNER[]        = "banner";
static const char TYPE_INTERSTITIAL[]  = "interstitial";
static const char TYPE_REWARDEDVIDEO[] = "rewardedVideo";

// valid ad types
static const NSArray *validAdTypes = @[
  @(TYPE_BANNER),
  @(TYPE_INTERSTITIAL),
  @(TYPE_REWARDEDVIDEO)
];

// banner ad sizes
static const char BANNER_STANDARD[] = "standard";
static const char BANNER_LEADER[]   = "leader";
static const char BANNER_MREC[]     = "mrec";
static const char BANNER_ADAPTIVE[] = "adaptive";

// valid banner ad sizes
static const NSArray *validBannerSizes = @[
  @(BANNER_STANDARD),
  @(BANNER_LEADER),
  @(BANNER_MREC),
  @(BANNER_ADAPTIVE)
];

// banner alignment
static const char BANNER_ALIGN_TOP[]    = "top";
static const char BANNER_ALIGN_CENTER[] = "center";
static const char BANNER_ALIGN_BOTTOM[] = "bottom";

// valid banner positions
static const NSArray *validBannerPositions = @[
  @(BANNER_ALIGN_TOP),
  @(BANNER_ALIGN_CENTER),
  @(BANNER_ALIGN_BOTTOM)
];

// event phases
static NSString * const PHASE_INIT                      = @"init";
static NSString * const PHASE_DISPLAYED                 = @"displayed";
static NSString * const PHASE_EXPANDED                  = @"expanded";
static NSString * const PHASE_COLLAPSED                  = @"collapsed";
static NSString * const PHASE_LOADED                    = @"loaded";
static NSString * const PHASE_FAILED                    = @"failed";
static NSString * const PHASE_HIDDEN                    = @"hidden";
static NSString * const PHASE_CLICKED                   = @"clicked";
static NSString * const PHASE_PLAYBACK_BEGAN            = @"playbackBegan";
static NSString * const PHASE_PLAYBACK_ENDED            = @"playbackEnded";
static NSString * const PHASE_RECEIVED_REWARD           = @"userReceivedReward";
static NSString * const PHASE_RECEIVED_IMPRESSION_DATA  = @"impressionData";

// message constants
static NSString * const ERROR_MSG   = @"ERROR: ";
static NSString * const WARNING_MSG = @"WARNING: ";

// missing keys
static const char CORONA_EVENT_DATA_KEY[] = "data";

// saved objects (apiKey, ad state, etc)
static NSMutableDictionary *applovinObjects;

// interstitial and rewarded: one instance and one status per ad unit ID, so several units of
// one format can be loaded in turn (the app's tiered waterfall). With a single unit per format
// this behaves exactly like the old one-instance-per-format code. The plugin never reloads an
// ad by itself: the app owns every load
static NSMutableDictionary *interstitialAds;   // ad unit ID -> MAInterstitialAd
static NSMutableDictionary *rewardedAds;       // ad unit ID -> MARewardedAd
static NSMutableDictionary *fullscreenStatus;  // ad unit ID -> CoronaApplovinAdStatus
static NSMutableDictionary *lastLoadedUnit;    // ad type -> ad unit ID most recently loaded

// event key carrying the ad unit ID on interstitial and rewarded events
static const char EVENT_AD_UNIT_ID_KEY[] = "adUnitId";

// ad dictionary keys
static NSString * const USER_SDK_KEY                      = @"userSdk";
static NSString * const USER_BANNER_INSTANCE_KEY          = @"userBanner";
static NSString * const USER_BANNER_CONTAINER_KEY         = @"userBannerContainer";
static NSString * const Y_RATIO_KEY                       = @"yRatio";    // used to calculate Corona -> UIKit coordinate ratio

// ad revenue field keys
static const char EVENT_REVENUE_AD_SOURCE_KEY[] = "adSource";
static const char EVENT_REVENUE_AD_FORMAT_KEY[] = "adFormat";
static const char EVENT_REVENUE_AD_UNIT_NAME_KEY[] = "adUnitName";
static const char EVENT_REVENUE_AD_REVENUE_VALUE_KEY[] = "value";
static const char EVENT_REVENUE_AD_IMPRESSION_ID_KEY[] = "impressionID";
static const char EVENT_REVENUE_AD_PLACEMENT_NAME_KEY[] = "placementName";
static const char EVENT_REVENUE_AD_COUNTRY_CODE_KEY[] = "countryCode";
static const char EVENT_REVENUE_AD_REV_PRECISION_KEY[] = "revenuePrecision";

// ----------------------------------------------------------------------------
// plugin class and delegate definitions
// ----------------------------------------------------------------------------

@interface CoronaApplovinAdStatus: NSObject

@property (nonatomic, strong) MAAd *ad;
@property (nonatomic, assign) BOOL isLoaded;
@property (nonatomic, assign) BOOL usingCoronaKey;
@property (nonatomic, assign) BOOL bannerIsVisible;

- (instancetype)initWithCoronaKey:(BOOL)usingCoronaKey;

@end

// ----------------------------------------------------------------------------

@interface CoronaApplovinDelegate : UIViewController <MAAdViewAdDelegate, MARewardedAdDelegate, MAAdDelegate, MAAdRevenueDelegate>

@property (nonatomic, assign) CoronaLuaRef      coronaListener;
@property (nonatomic, weak)   id<CoronaRuntime> coronaRuntime;
@property (nonatomic, copy)   NSString          *adType;

- (instancetype)initWithAdType:(NSString *)adType;
- (void)dispatchLuaEvent:(NSDictionary *)dict;
- (void)dispatchLuaEvent:(NSDictionary *)dict adUnitId:(NSString *)adUnitId;

@end

// ----------------------------------------------------------------------------

class ApplovinLibrary
{
  public:
    typedef ApplovinLibrary Self;
    
  public:
    static const char kName[];
    
  public:
    static int Open(lua_State *L);
    static int Finalizer(lua_State *L);
    static Self *ToLibrary(lua_State *L);
    
  protected:
    ApplovinLibrary();
    bool Initialize(CoronaLuaRef listener);
    
  public:
    static int init(lua_State *L);
    static int load(lua_State *L);
    static int show(lua_State *L);
    static int hide(lua_State *L);
    static int isLoaded(lua_State *L);
    static int setUserDetails(lua_State *L);
    static int setHasUserConsent(lua_State *L);
    static int setIsAgeRestrictedUser(lua_State *L);
    static int showDebugger(lua_State *L);
    static int setCreativeDebuggerEnabled(lua_State *L);
    
    
  private: // internal helper functions
    static void logMsg(lua_State *L, NSString *msgType,  NSString *errorMsg);
    static bool isSDKInitialized(lua_State *L);
    static NSDictionary *readStringPairs(lua_State *L, int index, NSString *optionName);
    static id fullscreenAdFor(const char *adType, NSString *adUnitId);
    static NSString *loadedUnitFor(const char *adType, NSString *adUnitId);
    
  private:
    NSString *functionSignature;                                  // used in logMsg to identify function
    UIViewController *coronaViewController;
    UIWindow *coronaWindow;
};

// ----------------------------------------------------------------------------

const char ApplovinLibrary::kName[] = PLUGIN_NAME;
CoronaApplovinDelegate *applovinInterstitialDelegate = nil;      // need to have multiple instances since some delegates
CoronaApplovinDelegate *applovinRewardedDelegate = nil;          // cannot detect adtype
CoronaApplovinDelegate *applovinBannerDelegate = nil;            //

// ----------------------------------------------------------------------------
// helper functions
// ----------------------------------------------------------------------------

// log message to console
void
ApplovinLibrary::logMsg(lua_State *L, NSString* msgType, NSString* errorMsg)
{
  Self *context = ToLibrary(L);
  
  if (context) {
    Self& library = *context;
    
    NSString *functionID = [library.functionSignature copy];
    if (functionID.length > 0) {
      functionID = [functionID stringByAppendingString:@", "];
    }
    
    CoronaLuaLogPrefix(L, [msgType UTF8String], UTF8StringWithFormat(@"%@%@", functionID, errorMsg));
  }
}

// check if SDK calls can be made
bool
ApplovinLibrary::isSDKInitialized(lua_State *L)
{
  // has init() been called?
  if (applovinInterstitialDelegate.coronaListener == NULL) {
    logMsg(L, ERROR_MSG, @"applovin.init() must be called before calling other API methods");
    return false;
  }

  return true;
}

// Read a Lua table of string keys and string values (options.extraParameters) at the given
// stack index. A pair that is not string = string is skipped with a warning, so a bad entry
// can never stop the SDK initialising or an ad loading
NSDictionary *
ApplovinLibrary::readStringPairs(lua_State *L, int index, NSString *optionName)
{
  NSMutableDictionary *pairs = [NSMutableDictionary dictionary];
  int tableIndex = (index < 0) ? (lua_gettop(L) + index + 1) : index;

  for (lua_pushnil(L); lua_next(L, tableIndex) != 0; lua_pop(L, 1)) {
    // lua_type, not lua_isstring: lua_isstring is true for numbers too
    if (lua_type(L, -2) != LUA_TSTRING || lua_type(L, -1) != LUA_TSTRING) {
      logMsg(L, WARNING_MSG, MsgFormat(@"%@: skipping a pair that is not string = string (%s = %s)", optionName, luaL_typename(L, -2), luaL_typename(L, -1)));
      continue;
    }
    pairs[@(lua_tostring(L, -2))] = @(lua_tostring(L, -1));
  }

  return pairs;
}

// The interstitial or rewarded instance for an ad unit ID, or nil if that unit was never loaded
id
ApplovinLibrary::fullscreenAdFor(const char *adType, NSString *adUnitId)
{
  if (adUnitId == nil) {
    return nil;
  }
  if (UTF8IsEqual(adType, TYPE_REWARDEDVIDEO)) {
    return rewardedAds[adUnitId];
  }
  return interstitialAds[adUnitId];
}

// Which ad unit of an interstitial/rewarded type to show or report as loaded: the named unit
// if it is ready; otherwise the most recently loaded unit if it is still ready; otherwise any
// ready unit of that type. nil when none is ready
NSString *
ApplovinLibrary::loadedUnitFor(const char *adType, NSString *adUnitId)
{
  NSDictionary *ads = UTF8IsEqual(adType, TYPE_REWARDEDVIDEO) ? rewardedAds : interstitialAds;

  if (adUnitId != nil) {
    id ad = ads[adUnitId];
    return (ad != nil && [ad isReady]) ? adUnitId : nil;
  }

  NSString *last = lastLoadedUnit[@(adType)];
  if (last != nil && [ads[last] isReady]) {
    return last;
  }

  for (NSString *unit in ads) {
    if ([ads[unit] isReady]) {
      return unit;
    }
  }

  return nil;
}

// ----------------------------------------------------------------------------
// plugin implementation
// ----------------------------------------------------------------------------

ApplovinLibrary::ApplovinLibrary()
:	coronaViewController(NULL)
{
}

bool
ApplovinLibrary::Initialize(void *platformContext)
{
  bool shouldInit = (applovinInterstitialDelegate == nil);
  
  if (shouldInit) {
    id<CoronaRuntime> runtime = (__bridge id<CoronaRuntime>)platformContext;
    coronaViewController = runtime.appViewController;
    coronaWindow = runtime.appWindow;
    
    // set up all delegates
    applovinInterstitialDelegate = [[CoronaApplovinDelegate alloc] initWithAdType:@(TYPE_INTERSTITIAL)];
    applovinInterstitialDelegate.coronaRuntime = runtime;
    applovinRewardedDelegate = [[CoronaApplovinDelegate alloc] initWithAdType:@(TYPE_REWARDEDVIDEO)];
    applovinRewardedDelegate.coronaRuntime = runtime;
    applovinBannerDelegate = [[CoronaApplovinDelegate alloc] initWithAdType:@(TYPE_BANNER)];
    applovinBannerDelegate.coronaRuntime = runtime;
    
    applovinObjects = [NSMutableDictionary new];
    interstitialAds = [NSMutableDictionary new];
    rewardedAds = [NSMutableDictionary new];
    fullscreenStatus = [NSMutableDictionary new];
    lastLoadedUnit = [NSMutableDictionary new];
  }
  
  return shouldInit;
}

// Open the library
int
ApplovinLibrary::Open(lua_State *L)
{
  // Register __gc callback
  const char kMetatableName[] = __FILE__; // Globally unique string to prevent collision
  CoronaLuaInitializeGCMetatable(L, kMetatableName, Finalizer);
  
  void *platformContext = CoronaLuaGetContext(L);
  
  // Set library as upvalue for each library function
  Self *library = new Self;
  
  if (library->Initialize(platformContext))
  {
    // Functions in library
    static const luaL_Reg kFunctions[] =
    {
      {"init", init},
      {"load", load},
      {"isLoaded", isLoaded},
      {"show", show},
      {"hide", hide},
      {"setUserDetails", setUserDetails},
      {"setHasUserConsent", setHasUserConsent},
      {"setIsAgeRestrictedUser", setIsAgeRestrictedUser},
      {"showDebugger", showDebugger},
      {"setCreativeDebuggerEnabled", setCreativeDebuggerEnabled},
        
        
      {NULL, NULL}
    };
    
    // Register functions as closures, giving each access to the
    // 'library' instance via ToLibrary()
    {
      CoronaLuaPushUserdata(L, library, kMetatableName);
      luaL_openlib(L, kName, kFunctions, 1); // leave "library" on top of stack
    }
  }
  
  return 1;
}

int
ApplovinLibrary::Finalizer(lua_State *L)
{
  Self *library = (Self *)CoronaLuaToUserdata(L, 1);
  
  // clean up
  for (NSString *unit in interstitialAds) {
    MAInterstitialAd *interstitial = interstitialAds[unit];
    interstitial.delegate = nil;
    interstitial.revenueDelegate = nil;
  }
  for (NSString *unit in rewardedAds) {
    MARewardedAd *rewardedAd = rewardedAds[unit];
    rewardedAd.delegate = nil;
    rewardedAd.revenueDelegate = nil;
  }
  [interstitialAds removeAllObjects];
  [rewardedAds removeAllObjects];
  [fullscreenStatus removeAllObjects];
  [lastLoadedUnit removeAllObjects];

  UIView *bannerContainer = applovinObjects[USER_BANNER_CONTAINER_KEY];
  [bannerContainer removeFromSuperview];

  MAAdView *bannerAd = nil;
  bannerAd = applovinObjects[USER_BANNER_INSTANCE_KEY];
  bannerAd.delegate = nil;
  bannerAd.revenueDelegate = nil;
  
  CoronaLuaDeleteRef(L, applovinInterstitialDelegate.coronaListener);
  CoronaLuaDeleteRef(L, applovinRewardedDelegate.coronaListener);
  CoronaLuaDeleteRef(L, applovinBannerDelegate.coronaListener);
  applovinInterstitialDelegate = nil;
  applovinRewardedDelegate = nil;
  applovinBannerDelegate = nil;
  
  // clear the saved ad objects
  [applovinObjects removeAllObjects];
  
  delete library;
  
  return 0;
}

ApplovinLibrary *
ApplovinLibrary::ToLibrary(lua_State *L)
{
  // library is pushed as part of the closure
  Self *library = (Self *)CoronaLuaToUserdata(L, lua_upvalueindex(1));
  return library;
}


// [Lua] applovinMax.init(listener, options)
int
ApplovinLibrary::init(lua_State *L)
{
  Self *context = ToLibrary(L);
  
  if (! context) { // abort if no valid context
    return 0;
  }
  
  Self& library = *context;
  
  library.functionSignature = @"applovin.init(listener, options)";
  
  // prevent init from being called twice
  if (applovinInterstitialDelegate.coronaListener != NULL) {
    logMsg(L, WARNING_MSG, @"init() should only be called once");
    return 0;
  }
  
  // check number of arguments
  int nargs = lua_gettop(L);
  if (nargs != 2) {
    logMsg(L, ERROR_MSG, MsgFormat(@"Expected 2 arguments, got %d", nargs));
    return 0;
  }
  
  NSString* privacyPolicy = nil;
    NSString* mediationProvider = @"max";
    NSString *sdkKey = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"AppLovinSdkKey"];
  NSMutableArray *testDeviceIds = [NSMutableArray array];
  NSDictionary *sdkExtraParameters = nil;
  bool verboseLogging = false;
//  bool testMode = false;
  bool startMuted = false;
  
  // get listener
  if (CoronaLuaIsListener(L, 1, PROVIDER_NAME)) {
    applovinInterstitialDelegate.coronaListener = CoronaLuaNewRef(L, 1);
    applovinRewardedDelegate.coronaListener = CoronaLuaNewRef(L, 1);
    applovinBannerDelegate.coronaListener = CoronaLuaNewRef(L, 1);
  }
  else {
    logMsg(L, ERROR_MSG, MsgFormat(@"listener expected, got: %s", luaL_typename(L, 1)));
    return 0;
  }
  
  // get options table
  if (lua_type(L, 2) == LUA_TTABLE) {
    for (lua_pushnil(L); lua_next(L, 2) != 0; lua_pop(L, 1)) {
      if (lua_type(L, -2) != LUA_TSTRING) {
        logMsg(L, ERROR_MSG, @"options must be a key/value table");
        return 0;
      }
      
      const char *key = lua_tostring(L, -2);
      
      
      if (UTF8IsEqual(key, "privacyPolicy")) {
        if (lua_type(L, -1) == LUA_TSTRING) {
          privacyPolicy = [NSString stringWithUTF8String:lua_tostring(L, -1)];
        }
        else {
          logMsg(L, ERROR_MSG, MsgFormat(@"options.privacyPolicy (string) expected, got: %s", luaL_typename(L, -1)));
          return 0;
        }
      }
      else if (UTF8IsEqual(key, "verboseLogging")) {
        if (lua_type(L, -1) == LUA_TBOOLEAN) {
          verboseLogging = lua_toboolean(L, -1);
        }
        else {
          logMsg(L, ERROR_MSG, MsgFormat(@"options.verboseLogging (boolean) expected, got: %s", luaL_typename(L, -1)));
          return 0;
        }
      }else if (UTF8IsEqual(key, "verboseLogging")) {
          if (lua_type(L, -1) == LUA_TBOOLEAN) {
            verboseLogging = lua_toboolean(L, -1);
          }
          else {
            logMsg(L, ERROR_MSG, MsgFormat(@"options.verboseLogging (boolean) expected, got: %s", luaL_typename(L, -1)));
            return 0;
          }
      }else if (UTF8IsEqual(key, "sdkKey")) {
          if (lua_type(L, -1) == LUA_TSTRING) {
              sdkKey = [NSString stringWithUTF8String:lua_tostring(L, -1)];
          }
          else {
            logMsg(L, ERROR_MSG, MsgFormat(@"options.sdkKey (string) expected, got: %s", luaL_typename(L, -1)));
            return 0;
          }
      }else if (UTF8IsEqual(key, "iOSSdkKey")) {
          if (lua_type(L, -1) == LUA_TSTRING) {
              sdkKey = [NSString stringWithUTF8String:lua_tostring(L, -1)];
          }
          else {
            logMsg(L, ERROR_MSG, MsgFormat(@"options.sdkKey (string) expected, got: %s", luaL_typename(L, -1)));
            return 0;
          }
      }else if (UTF8IsEqual(key, "testMode")) {
        if (lua_type(L, -1) == LUA_TBOOLEAN) {
			logMsg(L, WARNING_MSG, @"options.testMode (boolean) does not have effect anymore. Use testDeviceIds instead.");
        }
        else {
          logMsg(L, ERROR_MSG, MsgFormat(@"options.testMode (boolean) expected, got: %s", luaL_typename(L, -1)));
          return 0;
        }
      }else if (UTF8IsEqual(key, "testDeviceIds")) {
          if (lua_type(L, -1) == LUA_TTABLE) {
              int len = (int)lua_objlen(L, -1);
              for (int i = 1; i <= len; i++) {
                  lua_rawgeti(L, -1, i);
                  if (lua_type(L, -1) == LUA_TSTRING) {
                      [testDeviceIds addObject:[NSString stringWithUTF8String:lua_tostring(L, -1)]];
                  }
                  lua_pop(L, 1);
              }
          }
          else {
            logMsg(L, ERROR_MSG, MsgFormat(@"options.testDeviceIds (table) expected, got: %s", luaL_typename(L, -1)));
            return 0;
          }
      } else if (UTF8IsEqual(key, "startMuted")) {
          if (lua_type(L, -1) == LUA_TBOOLEAN) {
              startMuted = lua_toboolean(L, 1);
          }
          else {
            logMsg(L, ERROR_MSG, MsgFormat(@"options.startMuted (boolean) expected, got: %s", luaL_typename(L, -1)));
            return 0;
          }
        }
      else if (UTF8IsEqual(key, "extraParameters")) {
        // SDK-wide extra parameters (e.g. disable_b2b_ad_unit_ids), set before initialising.
        // A wrong type is ignored with a warning so it can never stop the SDK initialising
        if (lua_type(L, -1) == LUA_TTABLE) {
          sdkExtraParameters = readStringPairs(L, -1, @"options.extraParameters");
        }
        else {
          logMsg(L, WARNING_MSG, MsgFormat(@"options.extraParameters (table) expected, got: %s. Ignored", luaL_typename(L, -1)));
        }
      }
      else {
        logMsg(L, ERROR_MSG, MsgFormat(@"Invalid option '%s'", key));
        return 0;
      }
    }
  }
  else {
    logMsg(L, ERROR_MSG, MsgFormat(@"options (table) expected, got %s", luaL_typename(L, 2)));
    return 0;
  }
  
  
    // create Applovin SDK settings
    //  settings.autoPreloadAdSizes = @"NONE";
    //  settings.autoPreloadAdTypes = @"NONE";
    [ALSdk shared].settings.verboseLoggingEnabled = verboseLogging;
    [ALSdk shared].settings.muted = startMuted;

    NSLog(@"%s %s (%s)", PLUGIN_NAME, PLUGIN_VERSION, PLUGIN_PATCH);
    for (NSString *extraKey in sdkExtraParameters) {
      [[ALSdk shared].settings setExtraParameterForKey:extraKey value:sdkExtraParameters[extraKey]];
      NSLog(@"%s SDK extra parameter %@=%@", PLUGIN_NAME, extraKey, sdkExtraParameters[extraKey]);
    }

    ALSdkInitializationConfiguration *initConfig = [ALSdkInitializationConfiguration configurationWithSdkKey: sdkKey builderBlock:^(ALSdkInitializationConfigurationBuilder *builder) {

        builder.mediationProvider = ALMediationProviderMAX;
        if (testDeviceIds.count > 0) {
            builder.testDeviceAdvertisingIdentifiers = testDeviceIds;
        }
    }];
    [[ALSdk shared] initializeWithConfiguration: initConfig completionHandler:^(ALSdkConfiguration *sdkConfig) {
        NSDictionary *coronaEvent = @{
            @(CoronaEventPhaseKey()) : PHASE_INIT
        };
        [applovinInterstitialDelegate dispatchLuaEvent:coronaEvent];
    }];
    

  
  return 0;
}

// [Lua] applovinMax.load( adType, options )
int
ApplovinLibrary::load(lua_State *L)
{
  Self *context = ToLibrary(L);
  
  if (! context) { // abort if no valid context
    return 0;
  }
  
  Self& library = *context;
  
  library.functionSignature = @"applovinMax.load( adType, options )";
  
  if (! isSDKInitialized(L)) {
    return 0;
  }
  
  // check number of arguments
  // for backwards compatibility we need to accept 0 args
  int nargs = lua_gettop(L);
  if (nargs > 3) {
    logMsg(L, ERROR_MSG, MsgFormat(@"Expected 1 or 2 arguments, got %d", nargs));
    return 0;
  }
  
  bool rewarded = false;
  bool legacyAPI = true;
    NSString * unitId = NULL;
  const char *adType = NULL;
  const char *bannerSize = NULL;
  NSDictionary *adExtraParameters = nil; // set on the ad instance before loadAd
  
  // check args
  if (! lua_isnoneornil(L, 1)) {
    if (lua_type(L, 1) == LUA_TBOOLEAN) {
      rewarded = lua_toboolean(L, 1);
    }
    else if (lua_type(L, 1) == LUA_TSTRING) {
      legacyAPI = false;
      adType = lua_tostring(L, 1);
    }
    else {
      logMsg(L, ERROR_MSG, MsgFormat(@"adType (string) expected, got: %s", luaL_typename(L, 1)));
      return 0;
    }
  }
    lua_getfield(L, 2, "iOSUnitId");
    if (lua_isnil(L, 1)) {
        logMsg(L, ERROR_MSG, @"iOSUnitId expected, ads won't load without it");
    }
    lua_pop(L, 1);
  // get options table
  if (! lua_isnoneornil(L, 2)) {
    if (lua_type(L, 2) == LUA_TTABLE) {
      for (lua_pushnil(L); lua_next(L, 2) != 0; lua_pop(L, 1)) {
        if (lua_type(L, -2) != LUA_TSTRING) {
          logMsg(L, ERROR_MSG, @"options must be a key/value table");
          return 0;
        }
        
        const char *key = lua_tostring(L, -2);
        
        if (UTF8IsEqual(key, "bannerSize")) {
          if (lua_type(L, -1) == LUA_TSTRING) {
            bannerSize = lua_tostring(L, -1);
          }
          else {
            logMsg(L, ERROR_MSG, MsgFormat(@"options.bannerSize (string) expected, got: %s", luaL_typename(L, -1)));
            return 0;
          }
        }else if (UTF8IsEqual(key, "iOSUnitId")){
            if (lua_type(L, -1) == LUA_TSTRING) {
                unitId = [NSString stringWithUTF8String:lua_tostring(L, -1)];
            }
            else {
              logMsg(L, ERROR_MSG, MsgFormat(@"options.iOSUnitId (string) expected, got: %s", luaL_typename(L, -1)));
              return 0;
            }
        }
        else if (UTF8IsEqual(key, "androidUnitId")){
            //padding to prevent error
        }
        else if (UTF8IsEqual(key, "extraParameters")) {
          // per-instance extra parameters (e.g. disable_auto_retries); a wrong type is ignored
          if (lua_type(L, -1) == LUA_TTABLE) {
            adExtraParameters = readStringPairs(L, -1, @"options.extraParameters");
          }
          else {
            logMsg(L, WARNING_MSG, MsgFormat(@"options.extraParameters (table) expected, got: %s. Ignored", luaL_typename(L, -1)));
          }
        }
        else {
          logMsg(L, ERROR_MSG, MsgFormat(@"Invalid option '%s'", key));
          return 0;
        }
      }
    }
    else {
      logMsg(L, ERROR_MSG, MsgFormat(@"options (table) expected, got %s", luaL_typename(L, 2)));
      return 0;
    }
  }
  
  // validate
  if (! legacyAPI) {
    if (! [validAdTypes containsObject:@(adType)]) {
      logMsg(L, ERROR_MSG, MsgFormat(@"Invalid adType '%s'", adType));
      return 0;
    }
    
    if (UTF8IsEqual(adType, TYPE_REWARDEDVIDEO)) {
      rewarded = true;
    }
    else {
      rewarded = false;
    }

    // check banner size
    if (bannerSize != NULL) {
      if (! [validBannerSizes containsObject:@(bannerSize)]) {
        logMsg(L, ERROR_MSG, MsgFormat(@"Invalid banner size '%s'", bannerSize));
        return 0;
      }
    }
  }
  else {
    if (rewarded) {
      adType = TYPE_REWARDEDVIDEO;
    }
    else {
      adType = TYPE_INTERSTITIAL;
    }
  }
    if(unitId == NULL){
        logMsg(L, ERROR_MSG, MsgFormat(@"iOSUnitId is param is required in options table but found nil"));
        return 0;
    }
  
  // should we use our ids?
  NSUserDefaults *sharedPref = [NSUserDefaults standardUserDefaults];
  
  long currentAdCount = [sharedPref integerForKey:@(adType)];
  
  int savedRatio = 20; // current ratio 5% (1/20)
  const bool useCoronaKey = (currentAdCount % savedRatio == 0);
  

  
  if (rewarded) {
    // one shared instance per rewarded ad unit, created on its first load
    MARewardedAd *rewardedAd = rewardedAds[unitId];
    if (rewardedAd == nil) {
      rewardedAd = [MARewardedAd sharedWithAdUnitIdentifier: unitId];
      rewardedAd.delegate = applovinRewardedDelegate;
      rewardedAd.revenueDelegate = applovinRewardedDelegate;
      rewardedAds[unitId] = rewardedAd;
    }
    for (NSString *extraKey in adExtraParameters) {
      [rewardedAd setExtraParameterForKey:extraKey value:adExtraParameters[extraKey]];
    }

    // save extra ad status information not available in ad object
    CoronaApplovinAdStatus *adStatus = [[CoronaApplovinAdStatus alloc] initWithCoronaKey:useCoronaKey];
    fullscreenStatus[unitId] = adStatus;
    [rewardedAd loadAd];
  }
  else { // interstitial or banner ad
    if (UTF8IsEqual(adType, TYPE_BANNER)) {
      // calculate the Corona->device coordinate ratio.
      // we don't use display.contentScaleY here as there are cases where it's difficult to get the proper values to use
      // especially on Android. uses the same formula for iOS and Android for the sake of consistency.
      // re-calculate this value on every load as the ratio can change between orientation changes
      CGPoint point1 = {0, 0};
      CGPoint point2 = {1000, 1000};
      CGPoint uikitPoint1 = [applovinBannerDelegate.coronaRuntime coronaPointToUIKitPoint: point1];
      CGPoint uikitPoint2 = [applovinBannerDelegate.coronaRuntime coronaPointToUIKitPoint: point2];
      CGFloat yRatio = (uikitPoint2.y - uikitPoint1.y) / 1000.0;
      applovinObjects[Y_RATIO_KEY] = @(yRatio);
    
        MAAdView *bannerAd = applovinObjects[USER_BANNER_INSTANCE_KEY];
        UIView *oldContainer = applovinObjects[USER_BANNER_CONTAINER_KEY];

      // remove old banner
      if (oldContainer != nil) {
        [oldContainer removeFromSuperview];
      } else if (bannerAd != nil) {
        [bannerAd removeFromSuperview];
      }

      CGFloat screenWidth = library.coronaViewController.view.frame.size.width;
      CGFloat bannerHeight = 50.0f;
        MAAdFormat * bannerFormat =MAAdFormat.banner;
        BOOL useAdaptive = NO;
      if ((bannerSize == NULL) || (UTF8IsEqual(bannerSize, BANNER_STANDARD))) {
        bannerHeight = 50.0f;
          bannerFormat =MAAdFormat.banner;
      }
      else if (UTF8IsEqual(bannerSize, BANNER_LEADER)) {
        bannerHeight = 90.0f;
          bannerFormat =MAAdFormat.leader;
      }
      else if (UTF8IsEqual(bannerSize, BANNER_MREC)) {
        bannerHeight = 250.0f;
        screenWidth = 320.0f;
          bannerFormat =MAAdFormat.mrec;
      }
      else if (UTF8IsEqual(bannerSize, BANNER_ADAPTIVE)) {
          bannerFormat = MAAdFormat.banner;
          CGSize adaptiveSize = [bannerFormat adaptiveSizeForWidth:screenWidth];
          bannerHeight = adaptiveSize.height;
          useAdaptive = YES;
          NSLog(@"[ApplovinMax] Adaptive banner size: %fx%f", screenWidth, bannerHeight);
      }

      // Create a container UIView to isolate positioning from SDK's internal constraints
      UIView *containerView = [[UIView alloc] initWithFrame:CGRectMake(0, -bannerHeight * 2, screenWidth, bannerHeight)];
      containerView.clipsToBounds = NO;
      containerView.hidden = YES;

      MAAdViewConfiguration *adViewConfig = nil;
      if (useAdaptive) {
          adViewConfig = [MAAdViewConfiguration configurationWithBuilderBlock:^(MAAdViewConfigurationBuilder *builder) {
              builder.adaptiveType = MAAdViewAdaptiveTypeAnchored;
          }];
      }

      bannerAd = [[MAAdView alloc] initWithAdUnitIdentifier:unitId adFormat:bannerFormat configuration:adViewConfig];
      bannerAd.frame = containerView.bounds;
      bannerAd.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
      bannerAd.delegate = applovinBannerDelegate;
      bannerAd.revenueDelegate = applovinBannerDelegate;
      for (NSString *extraKey in adExtraParameters) {
        [bannerAd setExtraParameterForKey:extraKey value:adExtraParameters[extraKey]];
      }

      [containerView addSubview:bannerAd];
      [library.coronaViewController.view addSubview:containerView];

      applovinObjects[USER_BANNER_INSTANCE_KEY] = bannerAd;
      applovinObjects[USER_BANNER_CONTAINER_KEY] = containerView;

      // save extra ad status information not available in ad object
      CoronaApplovinAdStatus *adStatus = [[CoronaApplovinAdStatus alloc] initWithCoronaKey:useCoronaKey];
      applovinObjects[@(TYPE_BANNER)] = adStatus;

      [bannerAd loadAd];
    }
    else { // interstitial
      // a fresh instance on every load, as before, kept per ad unit. The replaced instance keeps
      // its delegate, so an ad of it that is still on screen still reports hidden
      MAInterstitialAd *interstitialAd = [[MAInterstitialAd alloc] initWithAdUnitIdentifier:unitId ];
      interstitialAd.delegate = applovinInterstitialDelegate;
      interstitialAd.revenueDelegate = applovinInterstitialDelegate;
      for (NSString *extraKey in adExtraParameters) {
        [interstitialAd setExtraParameterForKey:extraKey value:adExtraParameters[extraKey]];
      }
      interstitialAds[unitId] = interstitialAd;

      // save extra ad status information not available in ad object
      CoronaApplovinAdStatus *adStatus = [[CoronaApplovinAdStatus alloc] initWithCoronaKey:useCoronaKey];
      fullscreenStatus[unitId] = adStatus;
      [interstitialAd loadAd];
    }
  }
  
  return 0;
}

// [Lua] applovinMax.isLoaded( adType )
int
ApplovinLibrary::isLoaded(lua_State *L)
{
  Self *context = ToLibrary(L);
  
  if (! context) { // abort if no valid context
    return 0;
  }
  
  Self& library = *context;
  
  library.functionSignature = @"applovin.isLoaded( adType [, options] )";

  if (! isSDKInitialized(L)) {
    return 0;
  }

  // check number of arguments
  // for backwards compatibility we need to accept 0 args
  int nargs = lua_gettop(L);
  if (nargs > 2) {
    logMsg(L, ERROR_MSG, MsgFormat(@"Expected 1 or 2 arguments, got %d", nargs));
    return 0;
  }

  bool rewarded = false;
  bool legacyAPI = true;
  const char *adType = NULL;
    bool isAdLoaded = false;
  NSString *adUnitId = nil; // interstitial/rewarded: ask about this unit only (default: any loaded unit)

  // check options: { adUnitId = "..." }
  if (! lua_isnoneornil(L, 2)) {
    if (lua_type(L, 2) != LUA_TTABLE) {
      logMsg(L, ERROR_MSG, MsgFormat(@"options (table) expected, got %s", luaL_typename(L, 2)));
      return 0;
    }
    lua_getfield(L, 2, "adUnitId");
    if (lua_type(L, -1) == LUA_TSTRING) {
      adUnitId = @(lua_tostring(L, -1));
    }
    else if (! lua_isnil(L, -1)) {
      logMsg(L, ERROR_MSG, MsgFormat(@"options.adUnitId (string) expected, got: %s", luaL_typename(L, -1)));
      lua_pop(L, 1);
      return 0;
    }
    lua_pop(L, 1);
  }
  // check options
  if (! lua_isnoneornil(L, 1)) {
    if (lua_type(L, 1) == LUA_TBOOLEAN) {
      rewarded = lua_toboolean(L, 1);
    }
    else if (lua_type(L, 1) == LUA_TSTRING) {
      legacyAPI = false;
      adType = lua_tostring(L, 1);
    }
    else {
      logMsg(L, ERROR_MSG, MsgFormat(@"adType (string) expected, got: %s", luaL_typename(L, 1)));
      return 0;
    }
  }
  
  // validate
  if (! legacyAPI) {
    if (! [validAdTypes containsObject:@(adType)]) {
      logMsg(L, ERROR_MSG, MsgFormat(@"Invalid adType '%s'", adType));
      return 0;
    }
    
    if (UTF8IsEqual(adType, TYPE_REWARDEDVIDEO) || UTF8IsEqual(adType, TYPE_INTERSTITIAL)) {
        isAdLoaded = (loadedUnitFor(adType, adUnitId) != nil);
    } else if(UTF8IsEqual(adType, TYPE_BANNER)) {
        CoronaApplovinAdStatus *bannerStatus = applovinObjects[@(TYPE_BANNER)];
        if (bannerStatus) {
            isAdLoaded = bannerStatus.isLoaded;
        }
    }else {
      rewarded = false;
    }
  }
  
    
  
  lua_pushboolean(L, isAdLoaded);
  
  return 1;
}

// [Lua] applovin.hide( adType )
int
ApplovinLibrary::hide(lua_State *L)
{
  Self *context = ToLibrary(L);
  
  if (! context) { // abort if no valid context
    return 0;
  }
  
  Self& library = *context;
  
  library.functionSignature = @"applovin.hide( adType )";
  
  if (! isSDKInitialized(L)) {
    return 0;
  }
  
  // check number of arguments
  int nargs = lua_gettop(L);
  if (nargs != 1) {
    logMsg(L, ERROR_MSG, MsgFormat(@"Expected 1 argument, got %d", nargs));
    return 0;
  }
  
  const char *adType = NULL;
  
  // check options
  if (lua_type(L, 1) == LUA_TSTRING) {
    adType = lua_tostring(L, 1);
  }
  else {
    logMsg(L, ERROR_MSG, MsgFormat(@"adType (string) expected, got: %s", luaL_typename(L, 1)));
    return 0;
  }
  
  // validate
  if (! UTF8IsEqual(adType, TYPE_BANNER)) {
    logMsg(L, ERROR_MSG, MsgFormat(@"Invalid adType '%s'. Only banners can be hidden", adType));
    return 0;
  }
  
  CoronaApplovinAdStatus *adStatus = applovinObjects[@(TYPE_BANNER)];
  if ((adStatus == nil) || (adStatus.ad == nil) || (! adStatus.bannerIsVisible && ! adStatus.isLoaded)) {
    logMsg(L, ERROR_MSG, @"Banner not loaded");
    return 0;
  }
  
    MAAdView *bannerAd = applovinObjects[USER_BANNER_INSTANCE_KEY];

  // send hidden event
    NSDictionary *coronaEvent = @{
      @(CoronaEventPhaseKey()): PHASE_HIDDEN,
      @(CoronaEventTypeKey()): applovinBannerDelegate.adType
    };
    [applovinBannerDelegate dispatchLuaEvent:coronaEvent];

  UIView *containerView = applovinObjects[USER_BANNER_CONTAINER_KEY];
  if (containerView) {
    [containerView removeFromSuperview];
  } else {
    [bannerAd removeFromSuperview];
  }
  [applovinObjects removeObjectForKey:@(TYPE_BANNER)];
  [applovinObjects removeObjectForKey:USER_BANNER_INSTANCE_KEY];
  [applovinObjects removeObjectForKey:USER_BANNER_CONTAINER_KEY];
  
  return 0;
}

// [Lua] applovinMax.show( adType [, options] )
int
ApplovinLibrary::show(lua_State *L)
{
  Self *context = ToLibrary(L);
  
  if (! context) { // abort if no valid context
    return 0;
  }
  
  Self& library = *context;
  
  library.functionSignature = @"applovin.show( adType [, options] )";
  
  if (! isSDKInitialized(L)) {
    return 0;
  }
  
  // check number of arguments
  // for backwards compatibility we need to accept 0 args
  int nargs = lua_gettop(L);
  if (nargs > 2) {
    logMsg(L, ERROR_MSG, MsgFormat(@"Expected 1 or 2 arguments, got %d", nargs));
    return 0;
  }
  
  bool rewarded = false;
  bool legacyAPI = true;
  const char *placement = NULL;
  const char *adType = NULL;
  const char *yAlign = NULL;
  double yOffset = 0;
  bool useSafeArea = true;
  NSString *adUnitId = nil; // interstitial/rewarded: which loaded unit to show (default: see loadedUnitFor)
  
  // check ad type
  if (! lua_isnoneornil(L, 1)) {
    if (lua_type(L, 1) == LUA_TBOOLEAN) {
      rewarded = lua_toboolean(L, 1);
    }
    else if (lua_type(L, 1) == LUA_TSTRING) {
      legacyAPI = false;
      adType = lua_tostring(L, 1);
    }
    else {
      logMsg(L, ERROR_MSG, MsgFormat(@"adType (string) expected, got: %s", luaL_typename(L, 1)));
      return 0;
    }
  }
  
  // check options
  if (! lua_isnoneornil(L, 2)) {
    if (lua_type(L, 2) == LUA_TSTRING) {
      placement = lua_tostring(L, 2);
    }
    else if (lua_type(L, 2) == LUA_TTABLE) {
      for (lua_pushnil(L); lua_next(L, 2) != 0; lua_pop(L, 1)) {
        if (lua_type(L, -2) != LUA_TSTRING) {
          logMsg(L, ERROR_MSG, @"options must be a key/value table");
          return 0;
        }
        
        const char *key = lua_tostring(L, -2);
        
        if (UTF8IsEqual(key, "placement")) {
          if (lua_type(L, -1) == LUA_TSTRING) {
            placement = lua_tostring(L, -1);
          }
          else {
            logMsg(L, ERROR_MSG, MsgFormat(@"options.placement (string) expected, got: %s", luaL_typename(L, -1)));
            return 0;
          }
        }
        else if (UTF8IsEqual(key, "y")) {
          if (lua_type(L, -1) == LUA_TSTRING) {
            yAlign = lua_tostring(L, -1);
          }
          else if (lua_type(L, -1) == LUA_TNUMBER) {
            yOffset = lua_tonumber(L, -1);
          }
          else {
            logMsg(L, ERROR_MSG, MsgFormat(@"options.y (string or number) expected, got: %s", luaL_typename(L, -1)));
            return 0;
          }
        }
        else if (UTF8IsEqual(key, "safeArea")) {
          if (lua_type(L, -1) == LUA_TBOOLEAN) {
            useSafeArea = lua_toboolean(L, -1);
          }
          else {
            logMsg(L, ERROR_MSG, MsgFormat(@"options.safeArea (boolean) expected, got: %s", luaL_typename(L, -1)));
            return 0;
          }
        }
        else if (UTF8IsEqual(key, "adUnitId")) {
          if (lua_type(L, -1) == LUA_TSTRING) {
            adUnitId = @(lua_tostring(L, -1));
          }
          else {
            logMsg(L, ERROR_MSG, MsgFormat(@"options.adUnitId (string) expected, got: %s", luaL_typename(L, -1)));
            return 0;
          }
        }
        else {
          logMsg(L, ERROR_MSG, MsgFormat(@"Invalid option '%s'", key));
          return 0;
        }
      }
    }
    else {
      logMsg(L, ERROR_MSG, MsgFormat(@"options (table) expected, got: %s", luaL_typename(L, 2)));
      return 0;
    }
  }
  
  // validate
  if (! legacyAPI) {
    if (! [validAdTypes containsObject:@(adType)]) {
      logMsg(L, ERROR_MSG, MsgFormat(@"Invalid adType '%s'", adType));
      return 0;
    }
    
    if (UTF8IsEqual(adType, TYPE_REWARDEDVIDEO)) {
      rewarded = true;
    }
    else {
      rewarded = false;
    }

    if (yAlign != NULL) {
      if (! [validBannerPositions containsObject:@(yAlign)]) {
        logMsg(L, ERROR_MSG, MsgFormat(@"y '%s' invalid", yAlign));
        return 0;
      }
    }
  }
  
  if (rewarded) {
    NSString *unitId = loadedUnitFor(TYPE_REWARDEDVIDEO, adUnitId);
    if (unitId == nil) {
      logMsg(L, ERROR_MSG, (adUnitId != nil) ? MsgFormat(@"Rewarded video not loaded (%@)", adUnitId) : @"Rewarded video not loaded");
      return 0;
    }

      MARewardedAd *rewardedAd = fullscreenAdFor(TYPE_REWARDEDVIDEO, unitId);
      rewardedAd.delegate =applovinRewardedDelegate;
      if(placement){
          [rewardedAd showAdForPlacement:[NSString stringWithUTF8String:placement]];
      }else{
          [rewardedAd showAd];
      }
      
      
  }
  else {
    if (UTF8IsEqual(adType, TYPE_BANNER)) {
      CoronaApplovinAdStatus *adStatus = applovinObjects[@(TYPE_BANNER)];
      if ((adStatus == nil) || (adStatus.ad == nil) || (! adStatus.bannerIsVisible && ! adStatus.isLoaded)) {
        logMsg(L, ERROR_MSG, @"Banner not loaded");
        return 0;
      }
      else if (adStatus.bannerIsVisible) {
        logMsg(L, ERROR_MSG, @"Banner already visable");
        return 0;
      }

        MAAdView *bannerAd = applovinObjects[USER_BANNER_INSTANCE_KEY];
        UIView *containerView = applovinObjects[USER_BANNER_CONTAINER_KEY];
        UIView *parentView = library.coronaViewController.view;

      // get screen size
      CGFloat orientedWidth = parentView.frame.size.width;
      CGFloat orientedHeight = parentView.frame.size.height;

      // Use the container's height (set during load)
      CGFloat bannerHeight = containerView.frame.size.height;
      if (bannerHeight <= 0) {
          bannerHeight = 50.0f;
      }
      CGFloat bannerWidth = orientedWidth;

      // Calculate Y position
      CGFloat bannerY = 0;
      CGFloat safeTop = 0;
      CGFloat safeBottom = 0;
      if (@available(iOS 11.0, *)) {
          safeTop = parentView.safeAreaInsets.top;
          safeBottom = parentView.safeAreaInsets.bottom;
      }

      if (yAlign != NULL && UTF8IsEqual(yAlign, BANNER_ALIGN_BOTTOM)) {
          if (useSafeArea) {
              bannerY = orientedHeight - bannerHeight - safeBottom;
          } else {
              bannerY = orientedHeight - bannerHeight;
          }
      } else if (yAlign != NULL && UTF8IsEqual(yAlign, BANNER_ALIGN_CENTER)) {
          bannerY = (orientedHeight - bannerHeight) / 2.0f;
      } else if (yAlign != NULL && UTF8IsEqual(yAlign, BANNER_ALIGN_TOP)) {
          if (useSafeArea) {
              bannerY = safeTop;
          } else {
              bannerY = 0;
          }
      } else if (yAlign == NULL && yOffset != 0) {
          // Numeric y offset — use Corona's coordinate converter for accurate mapping
          CGPoint coronaPoint = {0, (CGFloat)yOffset};
          CGPoint uikitPoint = [applovinBannerDelegate.coronaRuntime coronaPointToUIKitPoint:coronaPoint];
          bannerY = floor(uikitPoint.y);

          // negative values count from bottom
          if (yOffset < 0) {
              bannerY = orientedHeight + bannerY;
          }
          if (bannerY + bannerHeight > orientedHeight) {
              logMsg(L, WARNING_MSG, @"Banner y position off screen. Adjusting position.");
              bannerY = orientedHeight - bannerHeight;
          }
          if (bannerY < 0) {
              logMsg(L, WARNING_MSG, @"Banner y position off screen. Adjusting position.");
              bannerY = 0;
          }
          NSLog(@"[ApplovinMax] SHOW numeric: coronaY=%f -> uikitY=%f -> bannerY=%f", yOffset, uikitPoint.y, bannerY);
      } else {
          // Default: top with safe area
          if (useSafeArea) {
              bannerY = safeTop;
          } else {
              bannerY = 0;
          }
      }

        // Position the container — SDK cannot interfere with a plain UIView's frame
        containerView.frame = CGRectMake(0, bannerY, bannerWidth, bannerHeight);
        bannerAd.frame = containerView.bounds;
        [parentView bringSubviewToFront:containerView];
        containerView.hidden = NO;
        [bannerAd startAutoRefresh];
        [bannerAd setHidden:NO];

        adStatus.bannerIsVisible = YES;

        NSLog(@"[ApplovinMax] SHOW yAlign: %s, yOffset: %f, useSafeArea: %d", yAlign ? yAlign : "NULL", yOffset, useSafeArea);
        NSLog(@"[ApplovinMax] SHOW bannerY: %f, safeTop: %f, safeBottom: %f", bannerY, safeTop, safeBottom);
        NSLog(@"[ApplovinMax] SHOW orientedHeight: %f, bannerHeight: %f, bannerWidth: %f", orientedHeight, bannerHeight, bannerWidth);
        NSLog(@"[ApplovinMax] SHOW container.frame: %@", NSStringFromCGRect(containerView.frame));
        NSLog(@"[ApplovinMax] SHOW container.hidden: %d, container.superview: %@", containerView.hidden, containerView.superview);
        NSLog(@"[ApplovinMax] SHOW bannerAd.frame: %@, bannerAd.hidden: %d", NSStringFromCGRect(bannerAd.frame), bannerAd.hidden);
        if(placement){
            bannerAd.placement = [NSString stringWithUTF8String:placement];
        }
      
      // the SDK automatically sends a 'displayed' event after load which doesn't follow Corona standards.
      // therefore we must manually send a 'displayed' event since the SDK was prevented to do so.
        NSDictionary *coronaEvent = @{
          @(CoronaEventPhaseKey()): PHASE_DISPLAYED,
          @(CoronaEventTypeKey()): applovinBannerDelegate.adType
        };
        [applovinBannerDelegate dispatchLuaEvent:coronaEvent];
    }
    else { // interstitial
      NSString *unitId = loadedUnitFor(TYPE_INTERSTITIAL, adUnitId);
      if (unitId == nil) {
        logMsg(L, ERROR_MSG, (adUnitId != nil) ? MsgFormat(@"Interstitial not loaded (%@)", adUnitId) : @"Interstitial not loaded");
        return 0;
      }

        MAInterstitialAd *interstitialAd = fullscreenAdFor(TYPE_INTERSTITIAL, unitId);
      
      if (placement != NULL) {
          
          [interstitialAd showAdForPlacement:[NSString stringWithUTF8String:placement]];
      }
      else {
        [interstitialAd showAd];
      }
    }
  }
  
  return 0;
}

// [Lua] applovin.setUserDetails( options )
int
ApplovinLibrary::setUserDetails(lua_State *L)
{
  Self *context = ToLibrary(L);
  
  if (! context) { // abort if no valid context
    return 0;
  }
  
  Self& library = *context;
  
  library.functionSignature = @"applovin.setUserDetails( options )";
  
  if (! isSDKInitialized(L)) {
    return 0;
  }
  
  // check number of arguments
  int nargs = lua_gettop(L);
  if (nargs != 1) {
    logMsg(L, ERROR_MSG, MsgFormat(@"Expected 1 argument, got %d", nargs));
    return 0;
  }
  
  const char *userId = NULL;
  
  // check options
  if (lua_type(L, 1) == LUA_TTABLE) {
    for (lua_pushnil(L); lua_next(L, 1) != 0; lua_pop(L, 1)) {
      if (lua_type(L, -2) != LUA_TSTRING) {
        logMsg(L, ERROR_MSG, @"options must be a key/value table");
        return 0;
      }
      
      const char *key = lua_tostring(L, -2);
      
      if (UTF8IsEqual(key, "userId")) {
        if (lua_type(L, -1) == LUA_TSTRING) {
          userId = lua_tostring(L, -1);
        }
        else {
          logMsg(L, ERROR_MSG, MsgFormat(@"options.userId (string) expected, got: %s", luaL_typename(L, -1)));
          return 0;
        }
      }
      else {
        logMsg(L, ERROR_MSG, MsgFormat(@"Invalid option '%s'", key));
        return 0;
      }
    }
  }
  else {
    logMsg(L, ERROR_MSG, MsgFormat(@"options (table) expected, got %s", luaL_typename(L, 1)));
    return 0;
  }
    if(userId){
        [ALSdk shared].settings.userIdentifier = @(userId);
    }
    
  
  return 0;
}

// [Lua] applovin.setHasUserConsent( bool )
int
ApplovinLibrary::setHasUserConsent(lua_State *L)
{
    Self *context = ToLibrary(L);

    if (! context) { // abort if no valid context
        return 0;
    }

    Self& library = *context;

    library.functionSignature = @"applovin.setHasUserConsent( bool )";

    if (! isSDKInitialized(L)) {
        return 0;
    }

    // check number of arguments
    int nargs = lua_gettop(L);
    if (nargs != 1) {
        logMsg(L, ERROR_MSG, MsgFormat(@"Expected 1 argument, got %d", nargs));
        return 0;
    }

    int hasUserConsent = NULL;

    // check options
    if (lua_type(L, 1) == LUA_TBOOLEAN) {
        hasUserConsent = lua_toboolean(L, -1);
    }
    else {
        logMsg(L, ERROR_MSG, MsgFormat(@"hasUserConsent (bool) expected, got %s", luaL_typename(L, 1)));
        return 0;
    }

    [ALPrivacySettings setHasUserConsent:hasUserConsent!=0];

    return 0;
}

// [Lua] applovin.setIsAgeRestrictedUser( bool )
int
ApplovinLibrary::setIsAgeRestrictedUser(lua_State *L)
{
    Self *context = ToLibrary(L);

    if (! context) { // abort if no valid context
        return 0;
    }

    Self& library = *context;

    library.functionSignature = @"applovin.setIsAgeRestrictedUser( bool )";

    if (! isSDKInitialized(L)) {
        return 0;
    }

    // check number of arguments
    int nargs = lua_gettop(L);
    if (nargs != 1) {
        logMsg(L, ERROR_MSG, MsgFormat(@"Expected 1 argument, got %d", nargs));
        return 0;
    }

    int isAgeRestrictedUser = NULL;

    // check options
    if (lua_type(L, 1) == LUA_TBOOLEAN) {
        isAgeRestrictedUser = lua_toboolean(L, -1);
    }
    else {
        logMsg(L, ERROR_MSG, MsgFormat(@"isAgeRestrictedUser (bool) expected, got %s", luaL_typename(L, 1)));
        return 0;
    }

    //[ALPrivacySettings setIsAgeRestrictedUser:isAgeRestrictedUser];

    return 0;
}

// [Lua] applovin.showDebugger( )
int
ApplovinLibrary::showDebugger(lua_State *L)
{
    Self *context = ToLibrary(L);

    if (! context) { // abort if no valid context
        return 0;
    }

    Self& library = *context;

    library.functionSignature = @"applovin.showDebugger()";

    if (! isSDKInitialized(L)) {
        return 0;
    }
    [[ALSdk shared] showMediationDebugger];


    return 0;
}


// [Lua] applovin.setCreativeDebuggerEnabled( bool )
int
ApplovinLibrary::setCreativeDebuggerEnabled(lua_State *L)
{
    Self *context = ToLibrary(L);

    if (! context) { // abort if no valid context
        return 0;
    }

    Self& library = *context;

    library.functionSignature = @"applovin.setCreativeDebuggerEnabled( bool )";

    if (! isSDKInitialized(L)) {
        return 0;
    }

    // check number of arguments
    int nargs = lua_gettop(L);
    if (nargs != 1) {
        logMsg(L, ERROR_MSG, MsgFormat(@"Expected 1 argument, got %d", nargs));
        return 0;
    }

    int creativeDebuggerEnabled = NULL;

    // check options
    if (lua_type(L, 1) == LUA_TBOOLEAN) {
        creativeDebuggerEnabled = lua_toboolean(L, -1);
    }
    else {
        logMsg(L, ERROR_MSG, MsgFormat(@"setCreativeDebuggerEnabled (bool) expected, got %s", luaL_typename(L, 1)));
        return 0;
    }

    [ALSdk shared].settings.creativeDebuggerEnabled = creativeDebuggerEnabled;

    

    return 0;
}
// ----------------------------------------------------------------------------
// delegate implementation
// ----------------------------------------------------------------------------

@implementation CoronaApplovinDelegate

- (instancetype)init {
  return [self initWithAdType:nil];
}

- (instancetype)initWithAdType:(NSString *)adType
{
  if (self = [super init]) {
    self.adType = adType;
    self.coronaListener = NULL;
    self.coronaRuntime = NULL;
  }
  
  return self;
}

// dispatch a new Lua event
- (void)dispatchLuaEvent:(NSDictionary *)dict
{
  [[NSOperationQueue mainQueue] addOperationWithBlock:^{
    lua_State *L = self.coronaRuntime.L;
    CoronaLuaRef coronaListener = self.coronaListener;
    bool hasErrorKey = false;
    
    // create new event
    CoronaLuaNewEvent(L, EVENT_NAME);
    
    for (NSString *key in dict) {
      CoronaLuaPushValue(L, [dict valueForKey:key]);
      lua_setfield(L, -2, key.UTF8String);
      
      if (! hasErrorKey) {
        hasErrorKey = [key isEqualToString:@(CoronaEventIsErrorKey())];
      }
    }
    
    // add error key if not in dict
    if (! hasErrorKey) {
      lua_pushboolean(L, false);
      lua_setfield(L, -2, CoronaEventIsErrorKey());
    }
    
    // add provider
    lua_pushstring(L, PROVIDER_NAME );
    lua_setfield(L, -2, CoronaEventProviderKey());
    
    CoronaLuaDispatchEvent(L, coronaListener, 0);
  }];
}

// dispatch a Lua event, adding the ad unit ID (adUnitId) on interstitial and rewarded events.
// Banner events are sent unchanged
- (void)dispatchLuaEvent:(NSDictionary *)dict adUnitId:(NSString *)adUnitId
{
  if (adUnitId == nil || [self.adType isEqualToString:@(TYPE_BANNER)]) {
    [self dispatchLuaEvent:dict];
    return;
  }

  NSMutableDictionary *withUnit = [dict mutableCopy];
  withUnit[@(EVENT_AD_UNIT_ID_KEY)] = adUnitId;
  [self dispatchLuaEvent:withUnit];
}



#pragma mark - MAAdDelegate Protocol

- (void)didLoadAd:(MAAd *)ad {
    // banner status is per format; interstitial and rewarded status is per ad unit
    BOOL isBanner = [self.adType isEqualToString:@(TYPE_BANNER)];
    CoronaApplovinAdStatus *adStatus = isBanner ? applovinObjects[self.adType] : fullscreenStatus[ad.adUnitIdentifier];
    [adStatus setAd:ad];
    [adStatus setIsLoaded:YES];
    if (! isBanner && ad.adUnitIdentifier != nil) {
        lastLoadedUnit[self.adType] = ad.adUnitIdentifier;
    }

    // send Corona Lua event
    NSDictionary *coronaEvent = @{
      @(CoronaEventPhaseKey()): PHASE_LOADED,
      @(CoronaEventTypeKey()): self.adType
    };
    [self dispatchLuaEvent:coronaEvent adUnitId:ad.adUnitIdentifier];

    // increment saved ad count
    NSUserDefaults *sharedPref = [NSUserDefaults standardUserDefaults];
    long currentAdCount = [sharedPref integerForKey:self.adType];
    [sharedPref setInteger:++currentAdCount forKey:self.adType];
}

// games.flick: no reload here. The stock plugin reloaded the rewarded instance after any format's
// failed load (2^n s backoff); the app now owns every retry and the tiered waterfall's hops
- (void)didFailToLoadAdForAdUnitIdentifier:(NSString *)adUnitIdentifier withError:(MAError *)error {
    // send Corona Lua event
    NSDictionary *coronaEvent = @{
      @(CoronaEventPhaseKey()): PHASE_FAILED,
      @(CoronaEventIsErrorKey()): @(true),
      @(CoronaEventTypeKey()): self.adType,
      @(CoronaEventResponseKey()): error.message
    };
    [self dispatchLuaEvent:coronaEvent adUnitId:adUnitIdentifier];
}

- (void)didClickAd:(MAAd *)ad {
    // send Corona Lua event
    NSDictionary *coronaEvent = @{
      @(CoronaEventPhaseKey()): PHASE_CLICKED,
      @(CoronaEventTypeKey()): self.adType
    };
    [self dispatchLuaEvent:coronaEvent adUnitId:ad.adUnitIdentifier];
}

// games.flick: no reload here either (the stock plugin reloaded both formats); the app reloads
// after the failed event
- (void)didFailToDisplayAd:(MAAd *)ad withError:(MAError *)error {
    // send Corona Lua event
    NSDictionary *coronaEvent = @{
      @(CoronaEventPhaseKey()): PHASE_FAILED,
      @(CoronaEventIsErrorKey()): @(true),
      @(CoronaEventTypeKey()): self.adType,
      @(CoronaEventResponseKey()): error.message
    };
    [self dispatchLuaEvent:coronaEvent adUnitId:ad.adUnitIdentifier];
}



#pragma mark - MAAdRevenueDelegate Protocol

- (void)didPayRevenueForAd:(nonnull MAAd *)ad {
        
    double revenue = ad.revenue; // In USD
        
    // Miscellaneous data
    NSString *countryCode = [ALSdk shared].configuration.countryCode; // "US" for the United States, etc - Note: Do not confuse this with currency code which is "USD" in most cases!
    NSString *networkName = ad.networkName; // Display name of the network that showed the ad (e.g. "AdColony")
    NSString *adUnitId = ad.adUnitIdentifier; // The MAX Ad Unit ID
    MAAdFormat *adFormat = ad.format; // The ad format of the ad (e.g. BANNER, MREC, INTERSTITIAL, REWARDED)
    NSString *placement =  ([ad.placement length] == 0) ? @"unknown" : ad.placement; //may be null
    NSString *networkPlacement = ad.networkPlacement; // The placement ID from the network that showed the ad
    NSString *revenuePrecision = ad.revenuePrecision;

    NSDictionary *coronaEvent = @{
      @(CoronaEventPhaseKey()): PHASE_RECEIVED_IMPRESSION_DATA,
      @(CoronaEventIsErrorKey()): @(false),
      @(CoronaEventTypeKey()): self.adType,
      @(EVENT_REVENUE_AD_REVENUE_VALUE_KEY): [NSNumber numberWithDouble:revenue],
      @(EVENT_REVENUE_AD_SOURCE_KEY): networkName,
      @(EVENT_REVENUE_AD_FORMAT_KEY): self.adType,
      @(EVENT_REVENUE_AD_UNIT_NAME_KEY): adUnitId,
      @(EVENT_REVENUE_AD_PLACEMENT_NAME_KEY): placement,
      @(EVENT_REVENUE_AD_IMPRESSION_ID_KEY): networkPlacement,
      @(EVENT_REVENUE_AD_COUNTRY_CODE_KEY): countryCode,
      @(EVENT_REVENUE_AD_REV_PRECISION_KEY): revenuePrecision
    };

    [self dispatchLuaEvent:coronaEvent adUnitId:adUnitId];
    
                
}


#pragma mark - MAAdViewAdDelegate Protocol

- (void)didExpandAd:(MAAd *)ad {
    // send Corona Lua event
    NSDictionary *coronaEvent = @{
      @(CoronaEventPhaseKey()): PHASE_EXPANDED,
      @(CoronaEventTypeKey()): self.adType
    };
    [self dispatchLuaEvent:coronaEvent];
    
}

- (void)didCollapseAd:(MAAd *)ad {
    // send Corona Lua event
    NSDictionary *coronaEvent = @{
      @(CoronaEventPhaseKey()): PHASE_COLLAPSED,
      @(CoronaEventTypeKey()): self.adType
    };
    [self dispatchLuaEvent:coronaEvent];
}


// ----------------------------------------------------------------------------

#pragma mark - MAAdDelegate Protocol


- (void)didDisplayAd:(MAAd *)ad {
    // Suppress for banner/mrec/leader — the SDK auto-fires this during load
    // when the view is in the hierarchy. We dispatch "displayed" manually from show() instead.
    if ([ad format] == MAAdFormat.banner || [ad format] == MAAdFormat.mrec || [ad format] == MAAdFormat.leader) {
        return;
    }
    NSDictionary *coronaEvent = @{
      @(CoronaEventPhaseKey()): PHASE_DISPLAYED,
      @(CoronaEventTypeKey()): self.adType
    };
    [self dispatchLuaEvent:coronaEvent adUnitId:ad.adUnitIdentifier];
}


// games.flick: no rewarded reload here; the app already reloads after hidden (the stock
// plugin's reload made that a double load)
- (void)didHideAd:(MAAd *)ad
{
    if (ad.format != MAAdFormat.mrec) {
        // send Corona Lua event
        NSDictionary *coronaEvent = @{
          @(CoronaEventPhaseKey()): PHASE_HIDDEN,
          @(CoronaEventTypeKey()): self.adType
        };
        [self dispatchLuaEvent:coronaEvent adUnitId:ad.adUnitIdentifier];
    }
}

#pragma mark - MARewardedAdDelegate Protocol

- (void)didStartRewardedVideoForAd:(MAAd *)ad {
    // send Corona Lua event
    NSDictionary *coronaEvent = @{
      @(CoronaEventPhaseKey()): PHASE_PLAYBACK_BEGAN,
      @(CoronaEventTypeKey()): self.adType
    };
    [self dispatchLuaEvent:coronaEvent adUnitId:ad.adUnitIdentifier];
}

- (void)didCompleteRewardedVideoForAd:(MAAd *)ad {
    NSDictionary *data = @{
      @"percentPlayed": @100,
      @"fullyWatched": @(YES)
    };
    
    // send Corona Lua event
    NSDictionary *coronaEvent = @{
      @(CoronaEventPhaseKey()): PHASE_PLAYBACK_ENDED,
      @(CoronaEventTypeKey()): self.adType,
      @(CORONA_EVENT_DATA_KEY): data
    };
    [self dispatchLuaEvent:coronaEvent adUnitId:ad.adUnitIdentifier];
}

- (void)didRewardUserForAd:(MAAd *)ad withReward:(MAReward *)reward
{
    
    NSDictionary *data = @{
      @"amount": @(reward.amount),
      @"label": reward.label
    };
    // send Corona Lua event
    NSDictionary *coronaEvent = @{
      @(CoronaEventPhaseKey()): PHASE_RECEIVED_REWARD,
      @(CoronaEventTypeKey()): self.adType,
      @(CORONA_EVENT_DATA_KEY): data
    };
    [self dispatchLuaEvent:coronaEvent adUnitId:ad.adUnitIdentifier];
}



@end

// ----------------------------------------------------------------------------

@implementation CoronaApplovinAdStatus

- (instancetype)init {
  return [self initWithCoronaKey:false];
}

- (instancetype)initWithCoronaKey:(BOOL)usingCoronaKey
{
  if (self = [super init]) {
    self.ad = nil;
    self.isLoaded = NO;
    self.usingCoronaKey = usingCoronaKey;
    self.bannerIsVisible = NO;
  }
  
  return self;
}

- (void)invalidateInfo
{
  self.ad = nil;
}

- (void)dealloc
{
  [self invalidateInfo];
}

@end

// ----------------------------------------------------------------------------


CORONA_EXPORT int luaopen_plugin_applovinMax(lua_State *L)
{
  return ApplovinLibrary::Open(L);
}
