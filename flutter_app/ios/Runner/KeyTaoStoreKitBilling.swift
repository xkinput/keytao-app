import Flutter
import StoreKit
import UIKit

@available(iOS 15.0, *)
@MainActor
final class KeyTaoStoreKitBilling {
    private let channel: FlutterMethodChannel
    private var products: [String: Product] = [:]
    private var transactions: [UInt64: Transaction] = [:]
    private var updates: Task<Void, Never>?

    init(channel: FlutterMethodChannel) {
        self.channel = channel
    }

    deinit { updates?.cancel() }

    private func payload(_ verification: VerificationResult<Transaction>) -> [String: String]? {
        guard case .verified(let transaction) = verification else { return nil }
        transactions[transaction.id] = transaction
        var data = [
            "status": "purchased",
            "productId": transaction.productID,
            "transactionId": String(transaction.id),
            "signedTransaction": verification.jwsRepresentation,
        ]
        if let accountToken = transaction.appAccountToken?.uuidString {
            data["accountToken"] = accountToken
        }
        return data
    }

    private func activeWindowScene() -> UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first(where: { $0.activationState == .foregroundActive })
            ?? scenes.first(where: { $0.activationState == .foregroundInactive })
            ?? scenes.first
    }

    func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as? [String: Any] ?? [:]
        Task { [self] in
            do {
                switch call.method {
                case "startUpdates":
                    if updates == nil {
                        updates = Task { [weak self] in
                            for await update in Transaction.updates {
                                guard !Task.isCancelled, let self else { return }
                                if let data = self.payload(update) {
                                    self.channel.invokeMethod("transactionUpdated", arguments: data)
                                }
                            }
                        }
                    }
                    for await update in Transaction.unfinished {
                        if let data = payload(update) {
                            channel.invokeMethod("transactionUpdated", arguments: data)
                        }
                    }
                    result(nil)
                case "loadProducts":
                    let ids = args["productIds"] as? [String] ?? []
                    let loaded = try await Product.products(for: ids)
                    for product in loaded { products[product.id] = product }
                    result(loaded.map { product -> [String: Any] in
                        var data: [String: Any] = [
                            "productId": product.id, "price": product.displayPrice,
                            "displayName": product.displayName, "description": product.description,
                        ]
                        if let period = product.subscription?.subscriptionPeriod {
                            data["period"] = ["value": period.value, "unit": String(describing: period.unit)] as [String: Any]
                        }
                        return data
                    })
                case "purchase":
                    guard let id = args["productId"] as? String, let product = products[id],
                          let token = args["appAccountToken"] as? String, let uuid = UUID(uuidString: token)
                    else { throw BillingError.invalidArguments }
                    let purchaseResult: Product.PurchaseResult
                    if #available(iOS 18.2, *), let scene = activeWindowScene() {
                        purchaseResult = try await product.purchase(
                            confirmIn: scene,
                            options: [.appAccountToken(uuid)]
                        )
                    } else {
                        purchaseResult = try await product.purchase(options: [.appAccountToken(uuid)])
                    }
                    switch purchaseResult {
                    case .success(let verification):
                        guard let data = payload(verification) else { throw BillingError.unverified }
                        result(data)
                    case .userCancelled: result(["status": "cancelled"])
                    case .pending: result(["status": "pending"])
                    @unknown default: throw BillingError.unverified
                    }
                case "finishTransaction":
                    guard let rawId = args["transactionId"] as? String, let id = UInt64(rawId)
                    else { throw BillingError.invalidArguments }
                    if let transaction = transactions[id] {
                        await transaction.finish()
                        transactions.removeValue(forKey: id)
                    }
                    result(nil)
                case "restorePurchases":
                    try await AppStore.sync()
                    var restored: [String: [String: String]] = [:]
                    for await update in Transaction.currentEntitlements {
                        if let data = payload(update), let id = data["transactionId"] { restored[id] = data }
                    }
                    for await update in Transaction.unfinished {
                        if let data = payload(update), let id = data["transactionId"] { restored[id] = data }
                    }
                    result(Array(restored.values))
                default: result(FlutterMethodNotImplemented)
                }
            } catch BillingError.unverified {
                result(FlutterError(code: "storekit_unverified", message: "StoreKit could not verify the transaction locally.", details: nil))
            } catch {
                result(FlutterError(code: "storekit", message: error.localizedDescription, details: nil))
            }
        }
    }

    private enum BillingError: Error {
        case invalidArguments
        case unverified
    }
}
