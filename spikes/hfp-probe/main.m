// hfp-probe: answers one question on real hardware.
// Does macOS grant a third-party app the Bluetooth voice (SCO) link when the Mac
// acts as a hands-free unit for a phone, using only Apple's public IOBluetooth API?
//
// It uses the system Bluetooth stack as is. It never switches Bluetooth off, never
// takes over the radio and never touches other devices' connections.

#import <Foundation/Foundation.h>
#import <IOBluetooth/IOBluetooth.h>
#import <CoreAudio/CoreAudio.h>

static NSFileHandle *gLogFile;

static void Log(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void Log(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.dateFormat = @"HH:mm:ss.SSS";
    NSString *line = [NSString stringWithFormat:@"%@  %@\n", [formatter stringFromDate:[NSDate date]], message];
    fputs(line.UTF8String, stdout);
    fflush(stdout);
    [gLogFile writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
}

#pragma mark - CoreAudio device list

static UInt32 ChannelCount(AudioObjectID device, AudioObjectPropertyScope scope) {
    AudioObjectPropertyAddress address = {kAudioDevicePropertyStreamConfiguration, scope, kAudioObjectPropertyElementMain};
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(device, &address, 0, NULL, &size) != noErr || size == 0) return 0;
    AudioBufferList *list = malloc(size);
    UInt32 channels = 0;
    if (AudioObjectGetPropertyData(device, &address, 0, NULL, &size, list) == noErr) {
        for (UInt32 i = 0; i < list->mNumberBuffers; i++) channels += list->mBuffers[i].mNumberChannels;
    }
    free(list);
    return channels;
}

static NSArray<NSString *> *AudioDevices(void) {
    NSMutableArray<NSString *> *result = [NSMutableArray array];
    AudioObjectPropertyAddress address = {kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &address, 0, NULL, &size) != noErr || size == 0) return result;
    AudioObjectID *ids = malloc(size);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, NULL, &size, ids) == noErr) {
        UInt32 count = size / sizeof(AudioObjectID);
        for (UInt32 i = 0; i < count; i++) {
            CFStringRef name = NULL;
            UInt32 nameSize = sizeof(name);
            AudioObjectPropertyAddress nameAddress = {kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
            if (AudioObjectGetPropertyData(ids[i], &nameAddress, 0, NULL, &nameSize, &name) != noErr || name == NULL) continue;
            UInt32 transport = 0;
            UInt32 transportSize = sizeof(transport);
            AudioObjectPropertyAddress transportAddress = {kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
            AudioObjectGetPropertyData(ids[i], &transportAddress, 0, NULL, &transportSize, &transport);
            BOOL bluetooth = (transport == kAudioDeviceTransportTypeBluetooth);
            [result addObject:[NSString stringWithFormat:@"%@ [in:%u out:%u%@]", (__bridge NSString *)name,
                               (unsigned)ChannelCount(ids[i], kAudioObjectPropertyScopeInput),
                               (unsigned)ChannelCount(ids[i], kAudioObjectPropertyScopeOutput),
                               bluetooth ? @" bluetooth" : @""]];
            CFRelease(name);
        }
    }
    free(ids);
    return result;
}

static void LogAudioDevices(NSString *title, NSArray<NSString *> *before) {
    NSArray<NSString *> *now = AudioDevices();
    Log(@"%@ (%lu audio devices)", title, (unsigned long)now.count);
    for (NSString *device in now) {
        BOOL isNew = before != nil && ![before containsObject:device];
        Log(@"    %@%@", device, isNew ? @"   <== NEW" : @"");
    }
}

#pragma mark - Probe

@interface Probe : NSObject <IOBluetoothHandsFreeDeviceDelegate>
@property (strong) IOBluetoothHandsFreeDevice *handsFree;
@property (strong) NSArray<NSString *> *audioBefore;
@property (assign) BOOL askedForSCO;
@end

@implementation Probe

- (void)startWithDevice:(IOBluetoothDevice *)device {
    self.audioBefore = AudioDevices();
    LogAudioDevices(@"Audio devices before connecting", nil);
    self.handsFree = [[IOBluetoothHandsFreeDevice alloc] initWithDevice:device delegate:self];
    if (self.handsFree == nil) {
        Log(@"RESULT: could not create the hands-free object. The public API refused at the first step.");
        exit(2);
    }
    Log(@"Connecting the hands-free control link to %@ ...", device.name);
    [self.handsFree connect];
}

// Base delegate: control link and voice link state.

- (void)handsFree:(IOBluetoothHandsFree *)device connected:(NSNumber *)status {
    Log(@"Control link connected, status=%@ (0 means success). Phone features=0x%x",
        status, (unsigned)[self.handsFree deviceSupportedFeatures]);
    Log(@"Call control is ready. Type 'help' for commands. Place or receive a call, then type 'sco'.");
}

- (void)handsFree:(IOBluetoothHandsFree *)device disconnected:(NSNumber *)status {
    Log(@"Control link disconnected, status=%@", status);
}

- (void)handsFree:(IOBluetoothHandsFree *)device scoConnectionOpened:(NSNumber *)status {
    Log(@"Voice link callback: opened, status=%@ (0 means success), isSCOConnected=%d",
        status, (int)[self.handsFree isSCOConnected]);
    if (status.intValue == 0) {
        Log(@"RESULT: macOS granted the voice link. Route A looks viable. Checking for the audio device ...");
    } else {
        Log(@"RESULT: macOS reported an error opening the voice link (0x%x). Route A fails here.", status.intValue);
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        LogAudioDevices(@"Audio devices with the voice link open", self.audioBefore);
    });
}

- (void)handsFree:(IOBluetoothHandsFree *)device scoConnectionClosed:(NSNumber *)status {
    Log(@"Voice link callback: closed, status=%@", status);
}

// Hands-free device delegate: what the phone tells us.

- (void)handsFree:(IOBluetoothHandsFreeDevice *)device isServiceAvailable:(NSNumber *)isServiceAvailable { Log(@"Phone: cellular service=%@", isServiceAvailable); }
- (void)handsFree:(IOBluetoothHandsFreeDevice *)device isCallActive:(NSNumber *)isCallActive { Log(@"Phone: call active=%@", isCallActive); }
- (void)handsFree:(IOBluetoothHandsFreeDevice *)device callSetupMode:(NSNumber *)callSetupMode { Log(@"Phone: call setup=%@ (0 none, 1 incoming, 2 outgoing, 3 remote ringing)", callSetupMode); }
- (void)handsFree:(IOBluetoothHandsFreeDevice *)device callHoldState:(NSNumber *)callHoldState { Log(@"Phone: hold state=%@", callHoldState); }
- (void)handsFree:(IOBluetoothHandsFreeDevice *)device signalStrength:(NSNumber *)signalStrength { Log(@"Phone: signal=%@/5", signalStrength); }
- (void)handsFree:(IOBluetoothHandsFreeDevice *)device isRoaming:(NSNumber *)isRoaming { Log(@"Phone: roaming=%@", isRoaming); }
- (void)handsFree:(IOBluetoothHandsFreeDevice *)device batteryCharge:(NSNumber *)batteryCharge { Log(@"Phone: battery=%@/5", batteryCharge); }
- (void)handsFree:(IOBluetoothHandsFreeDevice *)device incomingCallFrom:(NSString *)number { Log(@"Phone: INCOMING CALL from %@. Type 'answer' to accept it here.", number); }
- (void)handsFree:(IOBluetoothHandsFreeDevice *)device ringAttempt:(NSNumber *)ringAttempt { Log(@"Phone: ring %@", ringAttempt); }
- (void)handsFree:(IOBluetoothHandsFreeDevice *)device currentCall:(NSDictionary *)currentCall { Log(@"Phone: current call %@", currentCall); }
- (void)handsFree:(IOBluetoothHandsFreeDevice *)device subscriberNumber:(NSString *)subscriberNumber { Log(@"Phone: own number %@", subscriberNumber); }
- (void)handsFree:(IOBluetoothHandsFreeDevice *)device unhandledResultCode:(NSString *)resultCode { Log(@"Phone: unhandled result '%@'", resultCode); }

- (void)handleCommand:(NSString *)line {
    NSArray<NSString *> *parts = [[line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] componentsSeparatedByString:@" "];
    NSString *command = parts.firstObject.lowercaseString ?: @"";
    NSString *argument = parts.count > 1 ? parts[1] : nil;
    if (command.length == 0) return;
    Log(@"> %@", line);
    if ([command isEqualToString:@"help"]) {
        Log(@"Commands: sco | nosco | tocomputer | tophone | answer | hangup | dial <number> | status | audio | at <command> | quit");
    } else if ([command isEqualToString:@"sco"]) {
        self.askedForSCO = YES;
        Log(@"Asking macOS to open the voice link ...");
        [self.handsFree connectSCO];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            if (![self.handsFree isSCOConnected]) {
                Log(@"RESULT: 10 seconds after the request the voice link is still not open. Route A fails on this Mac and phone unless 'tocomputer' behaves differently.");
            }
        });
    } else if ([command isEqualToString:@"nosco"]) {
        [self.handsFree disconnectSCO];
    } else if ([command isEqualToString:@"tocomputer"]) {
        [self.handsFree transferAudioToComputer];
    } else if ([command isEqualToString:@"tophone"]) {
        [self.handsFree transferAudioToPhone];
    } else if ([command isEqualToString:@"answer"]) {
        [self.handsFree acceptCall];
    } else if ([command isEqualToString:@"hangup"]) {
        [self.handsFree endCall];
    } else if ([command isEqualToString:@"dial"] && argument != nil) {
        [self.handsFree dialNumber:argument];
    } else if ([command isEqualToString:@"status"]) {
        Log(@"control link=%d voice link=%d", (int)[self.handsFree isConnected], (int)[self.handsFree isSCOConnected]);
    } else if ([command isEqualToString:@"audio"]) {
        LogAudioDevices(@"Audio devices now", self.audioBefore);
    } else if ([command isEqualToString:@"at"] && argument != nil) {
        [self.handsFree sendATCommand:argument];
    } else if ([command isEqualToString:@"quit"]) {
        if ([self.handsFree isSCOConnected]) [self.handsFree disconnectSCO];
        [self.handsFree disconnect];
        Log(@"Disconnected. Log saved to ~/hfp-probe.log");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ exit(0); });
    } else {
        Log(@"Unknown command. Type 'help'.");
    }
}

@end

#pragma mark - main

static void ListPairedDevices(void) {
    NSArray *paired = [IOBluetoothDevice pairedDevices];
    printf("Paired Bluetooth devices:\n");
    for (IOBluetoothDevice *device in paired) {
        // 0x111F is the Hands-Free Audio Gateway service, which a phone offers.
        BOOL gateway = [device getServiceRecordForUUID:[IOBluetoothSDPUUID uuid16:0x111F]] != nil;
        printf("  %s  %-28s %s%s\n", device.addressString.UTF8String, (device.name ?: @"(no name)").UTF8String,
               device.isConnected ? "connected " : "", gateway ? "<== offers hands-free gateway" : "");
    }
    printf("\nRun: ./hfp-probe <address of the Pixel>\n");
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 2) {
            ListPairedDevices();
            return 0;
        }
        NSString *logPath = [NSHomeDirectory() stringByAppendingPathComponent:@"hfp-probe.log"];
        [[NSFileManager defaultManager] createFileAtPath:logPath contents:nil attributes:nil];
        gLogFile = [NSFileHandle fileHandleForWritingAtPath:logPath];

        NSString *address = [NSString stringWithUTF8String:argv[1]];
        IOBluetoothDevice *device = [IOBluetoothDevice deviceWithAddressString:address];
        if (device == nil) {
            fprintf(stderr, "No device with address %s. Run without arguments to list paired devices.\n", argv[1]);
            return 1;
        }
        NSProcessInfo *info = NSProcessInfo.processInfo;
        Log(@"hfp-probe on macOS %@, target %@ (%@)", info.operatingSystemVersionString, device.name, device.addressString);

        Probe *probe = [Probe new];
        [probe startWithDevice:device];

        NSFileHandle *input = NSFileHandle.fileHandleWithStandardInput;
        input.readabilityHandler = ^(NSFileHandle *handle) {
            NSData *data = handle.availableData;
            if (data.length == 0) return;
            NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
            for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
                dispatch_async(dispatch_get_main_queue(), ^{ [probe handleCommand:line]; });
            }
        };
        [[NSRunLoop mainRunLoop] run];
    }
    return 0;
}
