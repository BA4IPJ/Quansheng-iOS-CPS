import SwiftUI
import Combine

/// 轻量状态容器
final class StateBox<Value>: ObservableObject {
    @Published var value: Value
    init(_ value: Value) { self.value = value }
}

/// 与 SwiftUI @StateValue 等价的属性包装器（纯属性包装实现，不依赖宏插件）
@propertyWrapper
struct StateValue<Value>: DynamicProperty {
    @StateObject private var box: StateBox<Value>

    init(wrappedValue: Value) {
        _box = StateObject(wrappedValue: StateBox(wrappedValue))
    }

    var wrappedValue: Value {
        get { box.value }
        nonmutating set { box.value = newValue }
    }

    var projectedValue: Binding<Value> {
        Binding(get: { box.value }, set: { box.value = $0 })
    }
}

/// 与 SwiftUI @AppStorage 等价的字符串持久化包装器
@propertyWrapper
struct DefaultsValue: DynamicProperty {
    private let key: String
    @StateObject private var box: StateBox<String>

    init(wrappedValue: String, _ key: String) {
        self.key = key
        _box = StateObject(wrappedValue: StateBox(UserDefaults.standard.string(forKey: key) ?? wrappedValue))
    }

    var wrappedValue: String {
        get { box.value }
        nonmutating set {
            box.value = newValue
            UserDefaults.standard.set(newValue, forKey: key)
        }
    }

    var projectedValue: Binding<String> {
        Binding(get: { box.value }, set: { wrappedValue = $0 })
    }
}
