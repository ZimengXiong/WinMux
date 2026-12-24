import AppKit
import Common

/// Alternative name: AttrAddressibleStorage
protocol AxUiElementMock {
    func get<Attr: ReadableAttr>(_ attr: Attr) -> Attr.T?
    func getOrTimeout<Attr: ReadableAttr>(_ attr: Attr) -> ResOrTimeout<Attr.T>
    func containingWindowId() -> CGWindowID?
}

extension AxUiElementMock {
    func getOrTimeout<Attr: ReadableAttr>(_ attr: Attr) -> ResOrTimeout<Attr.T> { .res(get(attr)) }

    var cast: AXUIElement { self as! AXUIElement }
}
