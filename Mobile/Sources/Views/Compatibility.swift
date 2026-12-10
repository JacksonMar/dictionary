import SwiftUI

// I7 (IOS_PLAN DI1): мінімальна iOS — 16.0 (iPhone 8 / 8 Plus / X закінчуються на iOS 16.7). API, що з'явилися в
// iOS 17, викликаються лише за `#available(iOS 17.0, *)`; на iOS 17+ поведінка та сама, що й до I7, а на iOS 16 —
// найближчий еквівалент нижче. Нові виклики iOS 17+ API — лише через ці обгортки (або з власною перевіркою).

/// Порожній стан / стан помилки: на iOS 17+ — системний `ContentUnavailableView` (той самий вигляд, що й до I7), на
/// iOS 16 — `EmptyStateFallbackView` з тими самими символом і текстами.
struct EmptyStateView: View {
    let title: String
    let systemImage: String
    /// `nil` — лише заголовок (як `ContentUnavailableView(_:systemImage:)`).
    var description: String?

    var body: some View {
        if #available(iOS 17.0, *) {
            if let description {
                ContentUnavailableView {
                    Label(title, systemImage: systemImage)
                } description: {
                    Text(description)
                }
            } else {
                ContentUnavailableView(title, systemImage: systemImage)
            }
        } else {
            EmptyStateFallbackView(title: title, systemImage: systemImage, description: description)
        }
    }
}

/// Запасний порожній стан для iOS 16: символ SF, заголовок і необов'язковий опис по центру доступного простору.
struct EmptyStateFallbackView: View {
    let title: String
    let systemImage: String
    let description: String?

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 48))
                .foregroundStyle(Color.secondary)
                .accessibilityHidden(true)
            Text(title)
                .font(.title2)
                .fontWeight(.bold)
                .multilineTextAlignment(.center)
            if let description {
                Text(description)
                    .font(.callout)
                    .foregroundStyle(Color.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }
}

extension View {
    /// `onChange(of:initial:_:)` (iOS 17) з запасним шляхом для iOS 16: `onChange(of:perform:)` + одноразовий
    /// виклик при першій появі, якщо `initial == true` (як в iOS 17: дія отримує поточне значення; повторна поява
    /// того самого view — після повернення з push — дію вдруге не запускає). Дія отримує лише нове значення —
    /// старе жоден виклик застосунку не використовує.
    func onChangeCompat<Value: Equatable>(
        of value: Value,
        initial: Bool = false,
        _ action: @escaping (Value) -> Void
    ) -> some View {
        modifier(OnChangeCompatModifier(value: value, initial: initial, action: action))
    }
}

/// Реалізація `onChangeCompat(of:initial:_:)`.
struct OnChangeCompatModifier<Value: Equatable>: ViewModifier {
    let value: Value
    let initial: Bool
    let action: (Value) -> Void

    /// iOS 16: початковий виклик уже відбувся (для цієї ідентичності view).
    @State private var didRunInitial: Bool = false

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            content.onChange(of: value, initial: initial) { (_: Value, newValue: Value) in
                action(newValue)
            }
        } else {
            content
                .onChange(of: value) { (newValue: Value) in
                    action(newValue)
                }
                .onAppear {
                    guard initial, !didRunInitial else { return }
                    didRunInitial = true
                    action(value)
                }
        }
    }
}

extension ToolbarItemPlacement {
    /// Ліворуч на панелі навігації: `.topBarLeading` (iOS 17) / `.navigationBarLeading` (iOS 16; те саме місце).
    static var compatTopBarLeading: ToolbarItemPlacement {
        if #available(iOS 17.0, *) {
            return .topBarLeading
        } else {
            return .navigationBarLeading
        }
    }

    /// Праворуч на панелі навігації: `.topBarTrailing` (iOS 17) / `.navigationBarTrailing` (iOS 16; те саме місце).
    static var compatTopBarTrailing: ToolbarItemPlacement {
        if #available(iOS 17.0, *) {
            return .topBarTrailing
        } else {
            return .navigationBarTrailing
        }
    }
}
