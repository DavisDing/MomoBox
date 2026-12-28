/// Grouped household cards and individually addressed Home Assistant functions.
library;

enum HaConnectionStatus {
  online,
  offline,
  stale,
  syncing,
  unconfigured,
}

enum DeviceType {
  light,
  tv,
  climate,
  iceMaker,
  washer,
  switchDevice,
}

enum WasherState {
  idle,
  running,
  completed,
}

class SmartDevice {
  const SmartDevice({
    required this.id,
    required this.name,
    required this.room,
    required this.type,
    this.isOn = false,
    this.brightness = 80,
    this.temperature = 25.0,
    this.mode = '制冷',
    this.windSpeed = '自动',
    this.statusText = '已就绪',
    this.washerState = WasherState.idle,
    this.isReachable = true,
    this.cardId,
    this.features = const [],
    this.hasPower = true,
    this.hasBrightness = false,
    this.hasBrightnessReading = true,
    this.hasTarget = false,
    this.hardware = '',
    this.domain = '',
    this.deviceClass,
    this.modes = const [],
  });

  final String id;
  final String name;
  final String room;
  final DeviceType type;
  final bool isOn;
  final int brightness; // 0 - 100
  final double temperature; // 16.0 - 30.0
  final String mode; // 制冷 / 制热 / 送风 / 除湿
  final String windSpeed; // 自动 / 低速 / 中速 / 高速
  final String statusText;
  final WasherState washerState;
  final bool isReachable;
  final String? cardId;
  final List<SmartDevice> features;
  final bool hasPower;
  final bool hasBrightness;
  final bool hasBrightnessReading;
  final bool hasTarget;
  final String hardware;
  final String domain;
  final String? deviceClass;
  final List<String> modes;

  String get cardKey => cardId ?? id;
  Iterable<SmartDevice> get functions => features.isEmpty ? [this] : features;

  SmartDevice copyWith({
    String? id,
    String? name,
    String? room,
    DeviceType? type,
    bool? isOn,
    int? brightness,
    double? temperature,
    String? mode,
    String? windSpeed,
    String? statusText,
    WasherState? washerState,
    bool? isReachable,
    String? cardId,
    List<SmartDevice>? features,
    bool? hasPower,
    String? hardware,
  }) {
    return SmartDevice(
      id: id ?? this.id,
      name: name ?? this.name,
      room: room ?? this.room,
      type: type ?? this.type,
      isOn: isOn ?? this.isOn,
      brightness: brightness ?? this.brightness,
      temperature: temperature ?? this.temperature,
      mode: mode ?? this.mode,
      windSpeed: windSpeed ?? this.windSpeed,
      statusText: statusText ?? this.statusText,
      washerState: washerState ?? this.washerState,
      isReachable: isReachable ?? this.isReachable,
      cardId: cardId ?? this.cardId,
      features: features ?? this.features,
      hasPower: hasPower ?? this.hasPower,
      hasBrightness: hasBrightness,
      hasBrightnessReading: hasBrightnessReading,
      hasTarget: hasTarget,
      hardware: hardware ?? this.hardware,
      domain: domain,
      deviceClass: deviceClass,
      modes: modes,
    );
  }
}

enum ConsumableActionStatus {
  pending, // 待确认
  deducted, // 已由 NAS 服务端扣减
  ignored, // 已忽略
  insufficientStock, // 服务端库存不足，等待补货
}

class ConsumablePurchaseSuggestion {
  const ConsumablePurchaseSuggestion({
    required this.productId,
    required this.productName,
    required this.quantity,
    required this.unit,
  });

  final String productId;
  final String productName;
  final int quantity;
  final String unit;
}

class ConsumableLinkageLog {
  const ConsumableLinkageLog({
    required this.id,
    required this.deviceName,
    required this.eventSummary,
    required this.consumableName,
    required this.quantity,
    required this.unit,
    required this.status,
    required this.timestamp,
    this.purchaseSuggestions = const <ConsumablePurchaseSuggestion>[],
    this.ruleDescription = '设备事件触发耗材建议',
  });

  final String id;
  final String deviceName;
  final String eventSummary;
  final String consumableName;
  final int? quantity;
  final String unit;
  final ConsumableActionStatus status;
  final DateTime timestamp;
  final List<ConsumablePurchaseSuggestion> purchaseSuggestions;
  final String ruleDescription;

  ConsumableLinkageLog copyWith({
    ConsumableActionStatus? status,
  }) {
    return ConsumableLinkageLog(
      id: id,
      deviceName: deviceName,
      eventSummary: eventSummary,
      consumableName: consumableName,
      quantity: quantity,
      unit: unit,
      status: status ?? this.status,
      timestamp: timestamp,
      purchaseSuggestions: purchaseSuggestions,
      ruleDescription: ruleDescription,
    );
  }
}
