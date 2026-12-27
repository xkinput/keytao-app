package ink.rea.keytao_app

import com.android.billingclient.api.AcknowledgePurchaseParams
import com.android.billingclient.api.BillingClient
import com.android.billingclient.api.BillingClientStateListener
import com.android.billingclient.api.BillingFlowParams
import com.android.billingclient.api.BillingResult
import com.android.billingclient.api.ConsumeParams
import com.android.billingclient.api.PendingPurchasesParams
import com.android.billingclient.api.ProductDetails
import com.android.billingclient.api.Purchase
import com.android.billingclient.api.QueryProductDetailsParams
import com.android.billingclient.api.QueryPurchasesParams
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

internal data class ActivePurchasesQueryResult<T>(
    val purchases: List<Pair<T, String>>,
    val inappError: BillingResult?,
    val subsError: BillingResult?,
) {
    val firstError: BillingResult?
        get() = inappError ?: subsError
}

internal sealed interface AcknowledgeLookupResult<out T> {
    data class Found<T>(val purchase: T, val productType: String) : AcknowledgeLookupResult<T>
    data class RetryableError(val error: BillingResult) : AcknowledgeLookupResult<Nothing>
    data object NotFound : AcknowledgeLookupResult<Nothing>
}

internal object PlayBillingQueryMerge {
    fun <T> combine(
        inappResponse: BillingResult,
        inappPurchases: List<T>,
        subsResponse: BillingResult,
        subsPurchases: List<T>,
    ): ActivePurchasesQueryResult<T> {
        val inappOk = inappResponse.responseCode == BillingClient.BillingResponseCode.OK
        val subsOk = subsResponse.responseCode == BillingClient.BillingResponseCode.OK
        val subsUnsupported =
            subsResponse.responseCode == BillingClient.BillingResponseCode.FEATURE_NOT_SUPPORTED
        val combined = buildList {
            if (inappOk) {
                for (purchase in inappPurchases) {
                    add(purchase to BillingClient.ProductType.INAPP)
                }
            }
            if (subsOk) {
                for (purchase in subsPurchases) {
                    add(purchase to BillingClient.ProductType.SUBS)
                }
            }
        }
        return ActivePurchasesQueryResult(
            purchases = combined,
            inappError = if (inappOk) null else inappResponse,
            subsError = if (subsOk || subsUnsupported) null else subsResponse,
        )
    }

    fun <T> resolveAcknowledge(
        query: ActivePurchasesQueryResult<T>,
        matchesToken: (T) -> Boolean,
    ): AcknowledgeLookupResult<T> {
        val found = query.purchases.firstOrNull { (purchase, _) -> matchesToken(purchase) }
        if (found != null) {
            return AcknowledgeLookupResult.Found(found.first, found.second)
        }
        val error = query.firstError
        if (error != null) {
            return AcknowledgeLookupResult.RetryableError(error)
        }
        return AcknowledgeLookupResult.NotFound
    }
}

internal class OpenChannelResults {
    private val open = linkedSetOf<Slot>()
    private var closed = false

    private inner class Slot(private val raw: MethodChannel.Result) : MethodChannel.Result {
        private var answered = false

        private fun take(): Boolean = synchronized(this@OpenChannelResults) {
            if (answered) return false
            answered = true
            open.remove(this)
            true
        }

        override fun success(result: Any?) {
            if (take()) raw.success(result)
        }

        override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
            if (take()) raw.error(errorCode, errorMessage, errorDetails)
        }

        override fun notImplemented() {
            if (take()) raw.notImplemented()
        }
    }

    fun track(raw: MethodChannel.Result): MethodChannel.Result {
        val slot = synchronized(this) {
            if (closed) null else Slot(raw).also { open.add(it) }
        }
        if (slot == null) {
            raw.error("play_billing", "Google Play connection closed", null)
            return NO_OP
        }
        return slot
    }

    fun closeAll(
        code: String = "play_billing",
        message: String = "Google Play connection closed",
    ) {
        val snapshot = synchronized(this) {
            closed = true
            open.toList().also { open.clear() }
        }
        for (slot in snapshot) {
            slot.error(code, message, null)
        }
    }

    companion object {
        val NO_OP: MethodChannel.Result = object : MethodChannel.Result {
            override fun success(result: Any?) = Unit
            override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) = Unit
            override fun notImplemented() = Unit
        }
    }
}

internal class KeytaoPlayBilling(activity: MainActivity, messenger: BinaryMessenger) {
    private data class LoadedProduct(
        val details: ProductDetails,
        val productType: String,
        val offerToken: String?,
    )

    private val channel = MethodChannel(messenger, "keytao/billing/google")
    private val openResults = OpenChannelResults()
    private val products = mutableMapOf<String, LoadedProduct>()
    private val knownPurchases = mutableMapOf<String, Pair<Purchase, String?>>()
    private var pending: Pair<String, MethodChannel.Result>? = null
    private val waiting = mutableListOf<Pair<MethodChannel.Result, () -> Unit>>()
    private var connecting = false
    private var updatesEnabled = false
    private var disposed = false
    private val client = BillingClient.newBuilder(activity)
        .enablePendingPurchases(
            PendingPurchasesParams.newBuilder()
                .enableOneTimeProducts()
                .enablePrepaidPlans()
                .build(),
        )
        .enableAutoServiceReconnection()
        .setListener { response, purchases -> activityThread {
            val active = pending
            pending = null
            val purchased = purchases.orEmpty().filter { it.purchaseState == Purchase.PurchaseState.PURCHASED }
            val match = purchases.orEmpty().firstOrNull { purchase ->
                active?.first?.let { it in purchase.products } == true
            }
            if (active != null) {
                active.second.success(when {
                    !ok(response) -> status(response)
                    match == null -> mapOf("status" to "error")
                    match.purchaseState == Purchase.PurchaseState.PENDING -> mapOf("status" to "pending")
                    match in purchased -> payload(match, productTypeOf(match))
                    else -> mapOf("status" to "error")
                })
            }
            if (ok(response) && updatesEnabled) {
                for (purchase in purchased.filter { it != match }) {
                    channel.invokeMethod("transactionUpdated", payload(purchase, productTypeOf(purchase)))
                }
            }
        } }
        .build()

    init {
        channel.setMethodCallHandler { call, rawResult ->
            val result = openResults.track(rawResult)
            if (disposed) return@setMethodCallHandler
            when (call.method) {
                "startUpdates" -> {
                    updatesEnabled = true
                    result.success(null)
                    resume()
                }
                else -> connected(result) { handle(activity, call, result) }
            }
        }
    }

    private fun ok(response: BillingResult) =
        response.responseCode == BillingClient.BillingResponseCode.OK

    private fun status(response: BillingResult) = mapOf(
        "status" to if (response.responseCode == BillingClient.BillingResponseCode.USER_CANCELED) "cancelled" else "error",
        "code" to response.responseCode,
    )

    private fun failure(result: MethodChannel.Result, response: BillingResult) =
        result.error("play_billing", "Google Play Billing error ${response.responseCode}", null)

    private fun productTypeOf(purchase: Purchase): String? {
        val productId = purchase.products.singleOrNull()
        return productId?.let { products[it]?.productType }
            ?: knownPurchases[purchase.purchaseToken]?.second
    }

    private fun connected(result: MethodChannel.Result, action: () -> Unit) {
        if (disposed) return
        if (client.isReady) {
            action()
            return
        }
        waiting.add(result to action)
        if (connecting) return
        connecting = true
        client.startConnection(object : BillingClientStateListener {
            override fun onBillingSetupFinished(response: BillingResult) = activityThread {
                val calls = drain()
                for ((reply, work) in calls) if (ok(response)) work() else failure(reply, response)
            }

            override fun onBillingServiceDisconnected() = activityThread {
                for ((reply, _) in drain()) reply.error("play_billing", "Google Play disconnected", null)
            }
        })
    }

    private val main = android.os.Handler(android.os.Looper.getMainLooper())
    private fun activityThread(action: () -> Unit) {
        main.post {
            if (!disposed) action()
        }
    }

    private fun drain() = waiting.toList().also {
        waiting.clear()
        connecting = false
    }

    private fun payload(purchase: Purchase, productType: String?): Map<String, Any?> {
        val resolvedType = productType ?: knownPurchases[purchase.purchaseToken]?.second
        knownPurchases[purchase.purchaseToken] = purchase to resolvedType
        return mapOf(
            "status" to "purchased",
            "productId" to purchase.products.singleOrNull(),
            "productType" to resolvedType,
            "purchaseToken" to purchase.purchaseToken,
            "orderId" to purchase.orderId,
            "accountToken" to purchase.accountIdentifiers?.obfuscatedAccountId,
        )
    }

    private fun queryProducts(
        ids: List<String>,
        productType: String,
        onComplete: (BillingResult, List<ProductDetails>) -> Unit,
    ) {
        if (ids.isEmpty()) {
            onComplete(
                BillingResult.newBuilder().setResponseCode(BillingClient.BillingResponseCode.OK).build(),
                emptyList(),
            )
            return
        }
        val query = QueryProductDetailsParams.newBuilder().setProductList(ids.map {
            QueryProductDetailsParams.Product.newBuilder().setProductId(it)
                .setProductType(productType).build()
        }).build()
        client.queryProductDetailsAsync(query) { response, productDetailsResult -> activityThread {
            onComplete(response, productDetailsResult.productDetailsList)
        } }
    }

    private fun queryAllActivePurchases(onComplete: (ActivePurchasesQueryResult<Purchase>) -> Unit) {
        val inappParams = QueryPurchasesParams.newBuilder().setProductType(BillingClient.ProductType.INAPP).build()
        client.queryPurchasesAsync(inappParams) { inappResponse, inappPurchases -> activityThread {
            val subsParams = QueryPurchasesParams.newBuilder().setProductType(BillingClient.ProductType.SUBS).build()
            client.queryPurchasesAsync(subsParams) { subsResponse, subsPurchases -> activityThread {
                onComplete(
                    PlayBillingQueryMerge.combine(
                        inappResponse = inappResponse,
                        inappPurchases = inappPurchases,
                        subsResponse = subsResponse,
                        subsPurchases = subsPurchases,
                    ),
                )
            } }
        } }
    }

    private fun handle(activity: MainActivity, call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "loadProducts" -> {
                val ids = call.argument<List<String>>("productIds").orEmpty()
                if (ids.isEmpty()) {
                    result.success(emptyList<Any>())
                    return
                }
                // Prefer one-time consumable products (INAPP); fall back to prepaid subscription base plans (SUBS).
                queryProducts(ids, BillingClient.ProductType.INAPP) { inappResponse, inappList ->
                    if (!ok(inappResponse)) {
                        failure(result, inappResponse)
                        return@queryProducts
                    }
                    ids.forEach { products.remove(it) }
                    val items = mutableListOf<Map<String, Any>>()
                    val loadedIds = mutableSetOf<String>()
                    for (product in inappList) {
                        val offer = product.oneTimePurchaseOfferDetails ?: continue
                        products[product.productId] = LoadedProduct(product, BillingClient.ProductType.INAPP, null)
                        loadedIds.add(product.productId)
                        items.add(
                            mapOf(
                                "productId" to product.productId,
                                "productType" to BillingClient.ProductType.INAPP,
                                "price" to offer.formattedPrice,
                                "displayName" to product.name,
                                "description" to product.description,
                            ),
                        )
                    }
                    val remainingIds = ids.filterNot { it in loadedIds }
                    queryProducts(remainingIds, BillingClient.ProductType.SUBS) { subsResponse, subsList ->
                        if (!ok(subsResponse)) {
                            failure(result, subsResponse)
                            return@queryProducts
                        }
                        for (product in subsList) {
                            val offer = product.subscriptionOfferDetails.orEmpty().singleOrNull {
                                it.offerId == null
                            } ?: continue
                            val phases = offer.pricingPhases.pricingPhaseList
                            val phase = phases.lastOrNull() ?: continue
                            products[product.productId] = LoadedProduct(product, BillingClient.ProductType.SUBS, offer.offerToken)
                            items.add(
                                mapOf(
                                    "productId" to product.productId,
                                    "productType" to BillingClient.ProductType.SUBS,
                                    "price" to phase.formattedPrice,
                                    "displayName" to product.name,
                                    "description" to product.description,
                                    "pricingPhases" to phases.map {
                                        mapOf("price" to it.formattedPrice, "period" to it.billingPeriod,
                                            "cycleCount" to it.billingCycleCount, "recurrenceMode" to it.recurrenceMode)
                                    },
                                ),
                            )
                        }
                        result.success(items)
                    }
                }
            }
            "purchase" -> {
                val id = call.argument<String>("productId")
                val loaded = products[id]
                val account = call.argument<String>("obfuscatedAccountId")
                if (disposed ||
                    activity.isFinishing ||
                    activity.isDestroyed ||
                    pending != null ||
                    id == null ||
                    loaded == null ||
                    account.isNullOrEmpty() ||
                    account.length > 64
                ) {
                    result.error("play_billing", "Google Play purchase is unavailable", null)
                    return
                }
                val builder = BillingFlowParams.ProductDetailsParams.newBuilder()
                    .setProductDetails(loaded.details)
                if (loaded.offerToken != null) {
                    builder.setOfferToken(loaded.offerToken)
                }
                pending = id to result
                val response = client.launchBillingFlow(activity, BillingFlowParams.newBuilder()
                    .setProductDetailsParamsList(listOf(builder.build())).setObfuscatedAccountId(account).build())
                if (!ok(response)) {
                    pending = null
                    result.success(status(response))
                }
            }
            "restorePurchases" -> {
                queryAllActivePurchases { query ->
                    val error = query.firstError
                    if (error != null) {
                        failure(result, error)
                    } else {
                        result.success(
                            query.purchases
                                .filter { (purchase, _) -> purchase.purchaseState == Purchase.PurchaseState.PURCHASED }
                                .map { (purchase, type) -> payload(purchase, type) },
                        )
                    }
                }
            }
            "acknowledgePurchase" -> {
                val token = call.argument<String>("purchaseToken")
                if (token == null) {
                    result.error("play_billing", "Unknown Google Play purchase", null)
                    return
                }
                val entry = knownPurchases[token]
                val knownType = entry?.second
                if (entry != null && knownType != null) {
                    finalizePurchase(entry.first, knownType, token, result)
                } else {
                    queryAllActivePurchases { query ->
                        when (val lookup = PlayBillingQueryMerge.resolveAcknowledge(query) { it.purchaseToken == token }) {
                            is AcknowledgeLookupResult.Found -> {
                                knownPurchases[token] = lookup.purchase to lookup.productType
                                finalizePurchase(lookup.purchase, lookup.productType, token, result)
                            }
                            is AcknowledgeLookupResult.RetryableError -> failure(result, lookup.error)
                            AcknowledgeLookupResult.NotFound ->
                                result.error("play_billing", "Unknown Google Play purchase", null)
                        }
                    }
                }
            }
            else -> result.notImplemented()
        }
    }

    private fun finalizePurchase(
        purchase: Purchase,
        productType: String,
        token: String,
        result: MethodChannel.Result,
    ) {
        if (productType == BillingClient.ProductType.INAPP) {
            // Consume one-time prepaid packs after backend confirmation so users can buy again when exhausted.
            val consumeParams = ConsumeParams.newBuilder().setPurchaseToken(token).build()
            client.consumeAsync(consumeParams) { consumeResult, _ -> activityThread {
                if (ok(consumeResult) ||
                    consumeResult.responseCode == BillingClient.BillingResponseCode.ITEM_NOT_OWNED
                ) {
                    knownPurchases.remove(token)
                    result.success(null)
                } else {
                    failure(result, consumeResult)
                }
            } }
        } else if (purchase.isAcknowledged) {
            knownPurchases.remove(token)
            result.success(null)
        } else {
            // The verification endpoint can acknowledge first.
            val query = QueryPurchasesParams.newBuilder().setProductType(BillingClient.ProductType.SUBS).build()
            client.queryPurchasesAsync(query) { response, purchases -> activityThread {
                if (!ok(response)) {
                    failure(result, response)
                } else if (purchases.any { it.purchaseToken == token && it.isAcknowledged }) {
                    knownPurchases.remove(token)
                    result.success(null)
                } else {
                    val params = AcknowledgePurchaseParams.newBuilder().setPurchaseToken(token).build()
                    client.acknowledgePurchase(params) { acknowledgement -> activityThread {
                        if (ok(acknowledgement)) {
                            knownPurchases.remove(token)
                            result.success(null)
                        } else {
                            failure(result, acknowledgement)
                        }
                    } }
                }
            } }
        }
    }

    fun resume() {
        if (disposed || !updatesEnabled || pending != null) return
        connected(OpenChannelResults.NO_OP) {
            queryAllActivePurchases { query ->
                if (!disposed && updatesEnabled) {
                    for ((purchase, type) in query.purchases.filter { (p, t) ->
                        p.purchaseState == Purchase.PurchaseState.PURCHASED &&
                            (t == BillingClient.ProductType.INAPP || !p.isAcknowledged)
                    }) {
                        channel.invokeMethod("transactionUpdated", payload(purchase, type))
                    }
                }
            }
        }
    }

    fun dispose() {
        if (disposed) return
        disposed = true
        updatesEnabled = false
        channel.setMethodCallHandler(null)
        pending?.second?.error("play_billing", "Google Play purchase interrupted", null)
        pending = null
        drain()
        openResults.closeAll()
        client.endConnection()
    }
}
