#import <CoreBluetooth/CoreBluetooth.h>
#import <TargetConditionals.h>
#import <UIKit/UIKit.h>
#include "open_channel.h"
#include <godot_cpp/classes/ref_counted.hpp>
#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/godot.hpp>

using blelink::Bytes;
using blelink::OpenChannel;
using namespace godot;
namespace {
const NSUInteger MAX_EVENTS = 256;
static const char *RX = "b8dd9e39-79f9-4cab-b6ba-144f70a5a771";
static const char *TX = "01394e5c-975d-4cc5-9cb8-0e77fb85f8b4";
static NSData *nsdata(const Bytes &v) { return [NSData dataWithBytes:v.data() length:v.size()]; }
static Bytes bytes(NSData *v) {
    if (!v.length) return {};
    auto p = static_cast<const uint8_t *>(v.bytes);
    return Bytes(p, p + v.length);
}
static double now() { return NSProcessInfo.processInfo.systemUptime; }
static uint32_t electionToken() { return 1 + arc4random_uniform(INT32_MAX); }
// Eight ASCII bytes total including the version marker. Six base-36 digits
// encode the entire 31-bit token and fit the ten-byte scan-response budget.
static NSString *tokenName(uint32_t token) {
    char text[9] = "B2000000";
    constexpr char digits[] = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ";
    for (int i = 7; i >= 2; --i) { text[i] = digits[token % 36]; token /= 36; }
    return @(text);
}
static uint32_t nameToken(NSString *name) {
    if (name.length != 8 || ![name hasPrefix:@"B2"]) return 0;
    uint64_t value = 0;
    for (NSUInteger i=2; i<8; ++i) {
        unichar c = [name characterAtIndex:i];
        unsigned digit;
        if (c >= '0' && c <= '9') digit = c - '0';
        else if (c >= 'A' && c <= 'Z') digit = c - 'A' + 10;
        else return 0;
        value = value * 36 + digit;
    }
    return value > 0 && value <= INT32_MAX ? uint32_t(value) : 0;
}

}

@interface BLController : NSObject<CBCentralManagerDelegate, CBPeripheralManagerDelegate, CBPeripheralDelegate> {
    dispatch_queue_t _queue;
    dispatch_source_t _timer;
    id _backgroundObserver;
    CBCentralManager *_central;
    CBPeripheralManager *_server;
    CBPeripheral *_target;
    CBCharacteristic *_rx, *_tx;
    CBMutableCharacteristic *_serverRx, *_serverTx;
    CBMutableService *_published;
    CBCentral *_subscriber;
    NSMutableDictionary<NSUUID *, CBCentral *> *_subscribers;
    NSMutableDictionary<NSUUID *, NSDictionary *> *_peers;
    NSMutableArray<NSDictionary *> *_events;
    NSUInteger _eventBytes;
    NSString *_status, *_failure;
    CBUUID *_service;
    NSData *_info;
    NSInteger _mode, _role; // 0 none, 1 host, 2 client
    uint32_t _token;
    BOOL _active, _started, _linked, _prepared, _eligible;
    double _deadline, _chooseAt;
    OpenChannel _channel;
}
- (dispatch_queue_t)queue;
- (NSString *)status;
- (void)prepare;
- (BOOL)start:(NSString *)uuid mode:(NSInteger)mode info:(NSData *)info;
- (void)connectTo:(NSString *)identifier;
- (BOOL)send:(NSData *)data;
- (NSDictionary *)poll;
- (void)stop;
- (void)dispose;
@end

@implementation BLController
- (instancetype)init {
    if ((self = [super init])) {
        _queue = dispatch_queue_create("io.blelink.ios", DISPATCH_QUEUE_SERIAL);
        _events = [NSMutableArray array]; _peers = [NSMutableDictionary dictionary];
        _subscribers = [NSMutableDictionary dictionary];
        _status = @"permission_needed";
        __weak BLController *weakSelf = self;
        // Callbacks share the same owner queue; Godot only synchronously enters public API methods.
        _channel.onError = [weakSelf](const char *r) {
            BLController *s = weakSelf; if (s) s->_failure = @(r);
        };
        _channel.onHello = [weakSelf](const Bytes &b) {
            BLController *s = weakSelf; return s && [s greet:nsdata(b)];
        };
        _channel.onMessage = [weakSelf](const Bytes &b) {
            BLController *s = weakSelf;
            return s && s->_linked && [s emit:@{@"type":@"message", @"data":nsdata(b)} terminal:NO];
        };
        _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _queue);
        dispatch_source_set_timer(_timer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
        dispatch_source_set_event_handler(_timer, ^{ [weakSelf update]; });
        dispatch_resume(_timer);
        _backgroundObserver = [[NSNotificationCenter defaultCenter]
            addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil
            usingBlock:^(__unused NSNotification *note) {
                BLController *s = weakSelf;
                if (s) dispatch_async(s->_queue, ^{ if (s->_active) [s lose:@"app_backgrounded"]; });
            }];
    }
    return self;
}
- (dispatch_queue_t)queue { return _queue; }
- (BOOL)emit:(NSDictionary *)event terminal:(BOOL)terminal {
    NSUInteger count = [event[@"data"] length] + [event[@"info"] length];
    if (_events.count >= (terminal ? MAX_EVENTS : MAX_EVENTS-2) || count > blelink::MAX_BYTES - _eventBytes) return NO;
    [_events addObject:event]; _eventBytes += count; return YES;
}
- (NSDictionary *)poll {
    if (!_events.count) return @{};
    NSDictionary *e = _events[0];
    _eventBytes -= [e[@"data"] length] + [e[@"info"] length];
    [_events removeObjectAtIndex:0]; return e;
}
- (void)emitState:(NSString *)state terminal:(BOOL)terminal {
    if (![self emit:@{@"type":@"state", @"state":state} terminal:terminal] && !terminal) _failure = @"event_queue_full";
}
- (NSString *)status {
#if TARGET_OS_SIMULATOR
    return @"unsupported";
#endif
    CBManagerAuthorization authorization = CBManager.authorization;
    if (authorization == CBManagerAuthorizationDenied || authorization == CBManagerAuthorizationRestricted) return @"permission_denied";
    if (authorization == CBManagerAuthorizationNotDetermined) return @"permission_needed";
    return _status;
}
- (void)newManagers {
    _central = [[CBCentralManager alloc] initWithDelegate:self queue:_queue
        options:@{CBCentralManagerOptionShowPowerAlertKey:@NO}];
    _server = [[CBPeripheralManager alloc] initWithDelegate:self queue:_queue
        options:@{CBPeripheralManagerOptionShowPowerAlertKey:@NO}];
}
- (void)prepare {
#if TARGET_OS_SIMULATOR
    [self emit:@{@"type":@"status", @"status":@"unsupported"} terminal:NO];
    return;
#endif
    _prepared = YES;
    if (!_central || !_server) [self newManagers];
    else [self evaluateStatus];
    // Denied permissions are reported without waiting for a state transition.
    NSString *status = [self status];
    if ([status isEqual:@"permission_denied"]) {
        _prepared = NO;
        [self emit:@{@"type":@"status", @"status":status} terminal:NO];
    }
}
- (void)evaluateStatus {
    if (!_central || !_server) return;
    CBManagerAuthorization auth = CBManager.authorization;
    CBManagerState c = _central.state, p = _server.state;
    NSString *next = nil;
    if (auth == CBManagerAuthorizationDenied || auth == CBManagerAuthorizationRestricted ||
        c == CBManagerStateUnauthorized || p == CBManagerStateUnauthorized) next = @"permission_denied";
    else if (c == CBManagerStateUnsupported || p == CBManagerStateUnsupported) next = @"unsupported";
    else if (c == CBManagerStatePoweredOff || p == CBManagerStatePoweredOff) next = @"bluetooth_off";
    else if (c == CBManagerStatePoweredOn && p == CBManagerStatePoweredOn) next = @"ready";
    if (!next) return;
    BOOL changed = ![_status isEqual:next];
    _status = next;
    if (_prepared || changed) [self emit:@{@"type":@"status", @"status":next} terminal:NO];
    _prepared = NO;
    if (_active && ![next isEqual:@"ready"]) [self lose:next];
    else if (_active && !_started && [next isEqual:@"ready"]) [self begin];
}
- (void)centralManagerDidUpdateState:(CBCentralManager *)central {
    if (central == _central) [self evaluateStatus];
}
- (void)peripheralManagerDidUpdateState:(CBPeripheralManager *)peripheral {
    if (peripheral == _server) [self evaluateStatus];
}
- (BOOL)start:(NSString *)uuid mode:(NSInteger)mode info:(NSData *)info {
    NSUUID *validated = [[NSUUID alloc] initWithUUIDString:uuid];
    if (!validated || mode < 0 || mode > 2 || info.length > blelink::MAX_INFO ||
        _active || ![[self status] isEqual:@"ready"]) return NO;
    // Replace managers per session: old asynchronous callbacks cannot acquire new state.
    [self reset:YES];
    _active = YES; _service = [CBUUID UUIDWithNSUUID:validated]; _mode = mode;
    _info = [info copy]; _token = mode == 2 ? 0 : electionToken();
    _deadline = now() + 12;
    dispatch_source_set_timer(_timer, dispatch_time(DISPATCH_TIME_NOW, 0), 25 * NSEC_PER_MSEC, 5 * NSEC_PER_MSEC);
    [self newManagers]; return YES;
}
- (void)begin {
    _started = YES; _deadline = 0;
    [self emitState:@"searching" terminal:NO];
    if (_mode != 2) {
        _serverRx = [[CBMutableCharacteristic alloc] initWithType:[CBUUID UUIDWithString:@(RX)]
            properties:CBCharacteristicPropertyWrite value:nil permissions:CBAttributePermissionsWriteable];
        _serverTx = [[CBMutableCharacteristic alloc] initWithType:[CBUUID UUIDWithString:@(TX)]
            properties:CBCharacteristicPropertyIndicate value:nil permissions:CBAttributePermissionsReadable];
        _published = [[CBMutableService alloc] initWithType:_service primary:YES];
        _published.characteristics = @[_serverRx, _serverTx];
        [_server addService:_published];
    }
    if (_mode != 1) [_central scanForPeripheralsWithServices:@[_service]
            options:@{CBCentralManagerScanOptionAllowDuplicatesKey:@YES}];
}
- (void)peripheralManager:(CBPeripheralManager *)p didAddService:(CBService *)service error:(NSError *)error {
    if (p != _server || !_active || _role || service != _published) return;
    if (error) { [self advertiseFailed]; return; }
    [p startAdvertising:@{CBAdvertisementDataServiceUUIDsKey:@[_service],
        CBAdvertisementDataLocalNameKey:tokenName(_token)}];
}
- (void)peripheralManagerDidStartAdvertising:(CBPeripheralManager *)p error:(NSError *)error {
    if (p == _server && _active && !_role && error) [self advertiseFailed];
}
- (void)advertiseFailed {
    if (_mode == 1) { [self lose:@"advertise_failed"]; return; }
    [_server stopAdvertising]; [_server removeAllServices]; _token = 0;
}
- (void)centralManager:(CBCentralManager *)c didDiscoverPeripheral:(CBPeripheral *)p
    advertisementData:(NSDictionary<NSString *,id> *)ad RSSI:(NSNumber *)rssi {
    if (c != _central || !_active || _role || _mode == 1 || rssi.intValue == 127) return;
    NSData *manufacturer = ad[CBAdvertisementDataManufacturerDataKey];
    NSString *name = ad[CBAdvertisementDataLocalNameKey];
    NSData *info = [NSData data];
    uint32_t token = 0; BOOL known = NO;
    if (manufacturer.length >= 2) {
        const uint8_t *company = static_cast<const uint8_t *>(manufacturer.bytes);
        if (company[0] == 255 && company[1] == 255 && (manufacturer.length < 7 || manufacturer.length > 29 || company[2] != 2)) return;
    }
    if (manufacturer.length >= 7 && manufacturer.length <= 29) {
        const uint8_t *b = static_cast<const uint8_t *>(manufacturer.bytes);
        if (b[0] == 255 && b[1] == 255 && b[2] == 2) {
            token = (uint32_t(b[3]) << 24) | (uint32_t(b[4]) << 16) | (uint32_t(b[5]) << 8) | b[6];
            info = [manufacturer subdataWithRange:NSMakeRange(7, manufacturer.length - 7)]; known = token != 0;
        }
    }
    if (!known) { token = nameToken(name); known = token != 0; }
    // Apple's local name is best-effort. Explicit JOIN can select the service UUID even without a token;
    // AUTO requires a complete election token to avoid both phones becoming centrals.
    if (!known && _mode == 0) return;
    if (ad[CBAdvertisementDataIsConnectable] && ![ad[CBAdvertisementDataIsConnectable] boolValue]) return;
    double time = now();
    for (NSUUID *key in [_peers.allKeys copy]) if (time - [_peers[key][@"seen"] doubleValue] > 6) [_peers removeObjectForKey:key];
    NSDictionary *old = _peers[p.identifier];
    if (!old && _peers.count >= 128) return;
    BOOL report = !old || time - [old[@"reported"] doubleValue] >= 1 || ![old[@"info"] isEqual:info];
    _peers[p.identifier] = @{@"peripheral":p, @"token":@(token), @"info":info, @"rssi":rssi, @"seen":@(time),
        @"reported":@(report ? time : [old[@"reported"] doubleValue])};
    if (report) [self emit:@{@"type":@"peer", @"id":p.identifier.UUIDString, @"info":info, @"rssi":rssi} terminal:NO];
    if (_mode == 0 && !_chooseAt) _chooseAt = time + 1.2;
}
- (void)choose {
    _chooseAt = 0;
    NSDictionary *best = nil;
    for (NSDictionary *peer in _peers.allValues) {
        if (now() - [peer[@"seen"] doubleValue] <= 6 &&
            (!best || [peer[@"rssi"] intValue] > [best[@"rssi"] intValue])) best = peer;
    }
    if (!best) return;
    uint32_t other = [best[@"token"] unsignedIntValue];
    if (_token < other) [self connectPeripheral:best[@"peripheral"]];
    else if (_token == other && _token) {
        _token = electionToken();
        [_server stopAdvertising];
        [_server startAdvertising:@{CBAdvertisementDataServiceUUIDsKey:@[_service],
            CBAdvertisementDataLocalNameKey:tokenName(_token)}];
    }
}
- (void)connectTo:(NSString *)identifier {
    if (!_active || _role || _mode != 2) return;
    NSUUID *key = [[NSUUID alloc] initWithUUIDString:identifier];
    if (!key) return;
    NSDictionary *p = _peers[key];
    if (p && now() - [p[@"seen"] doubleValue] <= 6) [self connectPeripheral:p[@"peripheral"]];
}
- (void)connectPeripheral:(CBPeripheral *)p {
    _role = 2; _target = p; p.delegate = self;
    [_central stopScan]; [_server stopAdvertising]; [_server removeAllServices];
    [_subscribers removeAllObjects]; _deadline = now() + 12; [self emitState:@"connecting" terminal:NO];
    [_central connectPeripheral:p options:nil];
}
- (void)centralManager:(CBCentralManager *)c didConnectPeripheral:(CBPeripheral *)p {
    if (c == _central && _active && _role == 2 && p == _target) [p discoverServices:@[_service]];
}
- (void)centralManager:(CBCentralManager *)c didFailToConnectPeripheral:(CBPeripheral *)p error:(NSError *)error {
    if (c == _central && _active && p == _target) [self lose:@"connect_failed"];
}
- (void)centralManager:(CBCentralManager *)c didDisconnectPeripheral:(CBPeripheral *)p error:(NSError *)error {
    if (c == _central && _active && p == _target) [self lose:@"peer_left"];
}
- (void)peripheral:(CBPeripheral *)p didDiscoverServices:(NSError *)error {
    if (!_active || p != _target) return;
    if (!error) for (CBService *s in p.services) if ([s.UUID isEqual:_service]) {
        [p discoverCharacteristics:@[[CBUUID UUIDWithString:@(RX)], [CBUUID UUIDWithString:@(TX)]] forService:s]; return;
    }
    [self lose:@"service_missing"];
}
- (void)peripheral:(CBPeripheral *)p didDiscoverCharacteristicsForService:(CBService *)service error:(NSError *)error {
    if (!_active || p != _target) return;
    if (!error) for (CBCharacteristic *c in service.characteristics) {
        if ([c.UUID isEqual:[CBUUID UUIDWithString:@(RX)]]) _rx = c;
        else if ([c.UUID isEqual:[CBUUID UUIDWithString:@(TX)]]) _tx = c;
    }
    if (!_rx || !_tx || !(_rx.properties & CBCharacteristicPropertyWrite) || !(_tx.properties & CBCharacteristicPropertyIndicate)) {
        [self lose:@"service_missing"]; return;
    }
    [p setNotifyValue:YES forCharacteristic:_tx];
}
- (void)peripheral:(CBPeripheral *)p didUpdateNotificationStateForCharacteristic:(CBCharacteristic *)ch error:(NSError *)error {
    if (!_active || p != _target || ch != _tx) return;
    if (error || !ch.isNotifying) { [self lose:@"subscribe_failed"]; return; }
    if (_eligible) return;
    _eligible = YES;
    _channel.enqueue(bytes(_info), true); [self pump];
}
- (void)peripheral:(CBPeripheral *)p didWriteValueForCharacteristic:(CBCharacteristic *)ch error:(NSError *)error {
    if (!_active || p != _target || ch != _rx || !_eligible) return;
    _channel.complete(error == nil, now()); [self pump];
}
- (void)peripheral:(CBPeripheral *)p didUpdateValueForCharacteristic:(CBCharacteristic *)ch error:(NSError *)error {
    if (!_active || p != _target || ch != _tx || !_eligible) return;
    if (error) { [self lose:@"read_failed"]; return; }
    _channel.receive(bytes(ch.value), now()); [self pump];
}
- (void)peripheral:(CBPeripheral *)p didModifyServices:(NSArray<CBService *> *)invalidated {
    if (!_active || p != _target) return;
    for (CBService *s in invalidated) if ([s.UUID isEqual:_service]) { [self lose:@"peer_left"]; return; }
}
- (void)peripheralManager:(CBPeripheralManager *)p central:(CBCentral *)c didSubscribeToCharacteristic:(CBCharacteristic *)ch {
    if (_active && p == _server && ch == _serverTx && !_role && _subscribers.count < 4)
        _subscribers[c.identifier] = c;
}
- (void)peripheralManager:(CBPeripheralManager *)p central:(CBCentral *)c didUnsubscribeFromCharacteristic:(CBCharacteristic *)ch {
    if (!_active || p != _server || ch != _serverTx) return;
    [_subscribers removeObjectForKey:c.identifier];
    if (_role == 1 && [c.identifier isEqual:_subscriber.identifier]) [self lose:@"peer_left"];
}
- (void)peripheralManager:(CBPeripheralManager *)p didReceiveWriteRequests:(NSArray<CBATTRequest *> *)requests {
    if (!requests.count || p != _server) return;
    // CoreBluetooth requires one response per batch. Do not accept partial batches.
    CBATTRequest *request = requests.firstObject;
    if (requests.count != 1 || !_active || _role == 2 || request.characteristic != _serverRx ||
        request.offset != 0 || !request.value || request.value.length < 5 || request.value.length > 512) {
        [p respondToRequest:request withResult:CBATTErrorInvalidPdu]; return;
    }
    Bytes f = bytes(request.value);
    if (!_role) {
        CBCentral *candidate = _subscribers[request.central.identifier];
        if (!candidate || (f[0] != 1 && f[0] != 2) || blelink::sequence(f) != 0 ||
            f.size() - 5 > blelink::MAX_INFO || (f[0] == 1 && f.size() == 5)) {
            [p respondToRequest:request withResult:CBATTErrorWriteNotPermitted]; return;
        }
        _role = 1; _subscriber = candidate; _eligible = YES; _deadline = now() + 12;
        [_central stopScan]; [_server stopAdvertising]; [self emitState:@"connecting" terminal:NO];
    }
    if (![request.central.identifier isEqual:_subscriber.identifier]) {
        [p respondToRequest:request withResult:CBATTErrorWriteNotPermitted]; return;
    }
    _channel.receive(f, now());
    [p respondToRequest:request withResult:_failure ? CBATTErrorInvalidPdu : CBATTErrorSuccess];
    [self pump];
}
- (void)peripheralManagerIsReadyToUpdateSubscribers:(CBPeripheralManager *)p {
    if (p == _server) [self pump];
}
- (BOOL)greet:(NSData *)info {
    if (!_eligible || _linked) return NO;
    if (_role == 1 && !_channel.enqueue(bytes(_info), true)) return NO;
    if (![self emit:@{@"type":@"connected", @"is_host":@(_role == 1), @"info":info} terminal:NO]) return NO;
    _linked = YES; _deadline = 0; [_peers removeAllObjects];
    [self emitState:@"connected" terminal:NO];
    return YES;
}
- (BOOL)send:(NSData *)data {
    if (!_active || !_linked || !_channel.enqueue(bytes(data))) return NO;
    [self pump]; return YES;
}
- (void)pump {
    if (_failure) { NSString *r = _failure; [self lose:r]; return; }
    if (!_active || !_eligible) return;
    size_t limit = _role == 1 ? _subscriber.maximumUpdateValueLength :
        [_target maximumWriteValueLengthForType:CBCharacteristicWriteWithResponse];
    // CoreBluetooth exposes the per-operation limit, capped by the wire contract.
    // Avoid monopolizing the owner queue on peripheral queue admission.
    for (int i=0; i<8; ++i) {
        double time = now();
        const auto *f = _channel.next(limit, time);
        if (!f) break;
        NSData *data = nsdata(*f);
        if (_role == 2) {
            _channel.submitted(time);
            [_target writeValue:data forCharacteristic:_rx type:CBCharacteristicWriteWithResponse];
            break;
        }
        if (![_server updateValue:data forCharacteristic:_serverTx onSubscribedCentrals:@[_subscriber]]) {
            // Queue full is explicit backpressure. Wait for readiness or bounded retry.
            _channel.rejected(time); break;
        }
        // iOS reports queue admission, not indication completion. Transport ACK still
        // controls whole-message reservations; no retransmission after admission.
        _channel.submitted(time); _channel.complete(true,time);
    }
    if (_failure) { NSString *r = _failure; [self lose:r]; }
}
- (void)update {
    if (!_active) return;
    double time = now();
    if (_deadline && time >= _deadline) { [self lose:_started ? @"handshake_timeout" : @"connect_timeout"]; return; }
    if (_chooseAt && time >= _chooseAt && !_role) [self choose];
    _channel.tick(time); [self pump];
}
- (void)reset:(BOOL)clear {
    _active = _started = _eligible = _linked = NO; _role = 0; _deadline = _chooseAt = 0;
    dispatch_source_set_timer(_timer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
    _central.delegate = nil; _server.delegate = nil; _target.delegate = nil;
    [_central stopScan]; if (_target) [_central cancelPeripheralConnection:_target];
    [_server stopAdvertising]; [_server removeAllServices];
    _target = nil; _rx = nil; _tx = nil; _subscriber = nil; _serverRx = nil; _serverTx = nil; _published = nil;
    _central = nil; _server = nil; [_peers removeAllObjects]; [_subscribers removeAllObjects];
    _channel.reset(); _failure = nil;
    if (clear) { [_events removeAllObjects]; _eventBytes = 0; }
}
- (void)lose:(NSString *)reason {
    BOOL wasLinked = _linked;
    [self reset:NO];
    [self emit:wasLinked ? @{@"type":@"disconnected",@"reason":reason} : @{@"type":@"error",@"message":reason} terminal:YES];
    [self emitState:@"idle" terminal:YES];
}
- (void)stop { [self reset:YES]; }
- (void)dispose {
    [self stop]; dispatch_source_cancel(_timer);
    if (_backgroundObserver) [[NSNotificationCenter defaultCenter] removeObserver:_backgroundObserver];
    _backgroundObserver = nil;
}
@end

namespace {
String gdString(NSString *s) { return String::utf8(s.UTF8String ?: ""); }
NSString *nsString(const String &s) { return @(s.utf8().get_data()); }
PackedByteArray gdBytes(NSData *d) {
    PackedByteArray a; a.resize(d.length);
    if (d.length) memcpy(a.ptrw(),d.bytes,d.length);
    return a;
}
NSData *nsBytes(const PackedByteArray &a) { return [NSData dataWithBytes:a.ptr() length:a.size()]; }
}

class BleLinkIOS : public RefCounted {
    GDCLASS(BleLinkIOS, RefCounted)
    BLController *controller;
protected:
    static void _bind_methods() {
        ClassDB::bind_method(D_METHOD("getStatus"), &BleLinkIOS::get_status);
        ClassDB::bind_method(D_METHOD("prepare"), &BleLinkIOS::prepare);
        ClassDB::bind_method(D_METHOD("start", "service", "mode", "info"), &BleLinkIOS::start);
        ClassDB::bind_method(D_METHOD("connectTo", "id"), &BleLinkIOS::connect_to);
        ClassDB::bind_method(D_METHOD("stop"), &BleLinkIOS::stop);
        ClassDB::bind_method(D_METHOD("send", "data"), &BleLinkIOS::send_data);
        ClassDB::bind_method(D_METHOD("poll"), &BleLinkIOS::poll);
        ClassDB::bind_method(D_METHOD("openSettings", "page"), &BleLinkIOS::open_settings);
    }
public:
    BleLinkIOS() { controller = [[BLController alloc] init]; }
    ~BleLinkIOS() override {
        BLController *c = controller;
        dispatch_sync(c.queue, ^{ [c dispose]; });
    }
    String get_status() {
        __block NSString *result;
        dispatch_sync(controller.queue, ^{ result = [controller status]; });
        return gdString(result);
    }
    void prepare() { dispatch_sync(controller.queue, ^{ [controller prepare]; }); }
    bool start(const String &service, int mode, const PackedByteArray &info) {
        if (info.size() > blelink::MAX_INFO) return false;
        NSString *uuid = nsString(service); NSData *data = nsBytes(info); __block BOOL ok;
        dispatch_sync(controller.queue, ^{ ok = [controller start:uuid mode:mode info:data]; }); return ok;
    }
    void connect_to(const String &id) {
        NSString *value = nsString(id);
        dispatch_sync(controller.queue, ^{ [controller connectTo:value]; });
    }
    void stop() { dispatch_sync(controller.queue, ^{ [controller stop]; }); }
    bool send_data(const PackedByteArray &payload) {
        if (payload.size() > blelink::MAX_MESSAGE) return false;
        NSData *data = nsBytes(payload); __block BOOL ok;
        dispatch_sync(controller.queue, ^{ ok = [controller send:data]; }); return ok;
    }
    Dictionary poll() {
        __block NSDictionary *e;
        dispatch_sync(controller.queue, ^{ e = [controller poll]; });
        Dictionary result;
        for (NSString *key in e) {
            id v = e[key];
            if ([v isKindOfClass:NSData.class]) result[gdString(key)] = gdBytes(v);
            else if ([v isKindOfClass:NSString.class]) result[gdString(key)] = gdString(v);
            else if ([key isEqual:@"is_host"]) result[gdString(key)] = [v boolValue] == YES;
            else if ([v isKindOfClass:NSNumber.class]) result[gdString(key)] = int64_t([v longLongValue]);
        }
        return result;
    }
    void open_settings(const String &) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [UIApplication.sharedApplication openURL:[NSURL URLWithString:UIApplicationOpenSettingsURLString] options:@{} completionHandler:nil];
        });
    }
};

static void initialize(ModuleInitializationLevel level) {
    if (level == MODULE_INITIALIZATION_LEVEL_SCENE) GDREGISTER_CLASS(BleLinkIOS);
}
static void uninitialize(ModuleInitializationLevel) {}
extern "C" GDExtensionBool GDE_EXPORT ble_link_ios_init(GDExtensionInterfaceGetProcAddress get_proc_address,
    GDExtensionClassLibraryPtr library, GDExtensionInitialization *initialization) {
    GDExtensionBinding::InitObject init(get_proc_address, library, initialization);
    init.register_initializer(initialize);
    init.register_terminator(uninitialize);
    init.set_minimum_library_initialization_level(MODULE_INITIALIZATION_LEVEL_SCENE);
    return init.init();
}
