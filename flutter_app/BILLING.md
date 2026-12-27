# Native prepaid billing builds

- App Store: `flutter build ipa --dart-define=KEYTAO_BILLING_CHANNEL=app_store` (or `scripts/build-flutter-ios.sh --billing-channel app_store` for unsigned IPA workflows)
- Google Play: `ORG_GRADLE_PROJECT_keytaoBillingChannel=google_play flutter build appbundle --dart-define=KEYTAO_BILLING_CHANNEL=google_play`
- Direct distribution: use the standard build command. The Android build excludes the Play Billing SDK.

Run the commands from `flutter_app`. Android also accepts `-PkeytaoBillingChannel=google_play` when invoking Gradle directly with the matching Flutter Dart define. Store build jobs must use the corresponding flags.

All AI quotas are strictly prepaid and hard-stop when free trial or purchased usage/period runs out (no auto-renewal, no pay-as-you-go overage).

- **iOS (StoreKit 2)**: Uses `Product.purchase(confirmIn:options:)` on iOS 18.2+ (falling back to `product.purchase(options:)` on iOS 15–18.1), `Transaction.updates` / `Transaction.unfinished`, and `AppStore.sync()`. Configure App Store Connect products as **Non-Renewing Subscriptions** (or **Consumables**) so purchases never auto-renew. Both `Runner` and `KeyTaoKeyboard` include `PrivacyInfo.xcprivacy` manifests.
- **Android (Google Play Billing Library 9.2.1)**: Uses `BillingClient` with `enableAutoServiceReconnection()`, `PendingPurchasesParams` (one-time + prepaid plans), and `QueryProductDetailsResult`. Configure Play Console products as **One-time consumable products (`INAPP`)** (consumed after backend verification so users can repurchase when exhausted) or **Prepaid subscription base plans (`SUBS`, non-renewing)**. See [Google Play Billing Library version deprecation](https://developer.android.com/google/play/billing/deprecation-faq).

Configure a unique store product ID per plan in the backend. The entitlement endpoint supplies the product IDs and the signed-in user's store account tokens. Configure the Apple and Google verification credentials on the backend before testing purchases.

Use StoreKit sandbox and a Play internal testing build to validate localized prices, pending payments, purchase verification, and Restore Purchases. StoreKit finishes a verified transaction after backend confirmation. Google Play consumes verified one-time `INAPP` purchases (or acknowledges prepaid `SUBS` purchases if not already acknowledged by the backend).
