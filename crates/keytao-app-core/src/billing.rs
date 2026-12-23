use crate::{
    Core, CoreError,
    account::{API_BASE, ApiClient},
};
use reqwest::Method;
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use serde_json::{Value, json};

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AiEntitlement {
    pub tier: String,
    pub status: String,
    pub plan_name: Option<String>,
    pub expires_at: Option<String>,
    pub days_remaining: u32,
    pub is_unlimited: bool,
    pub can_claim_trial: bool,
    pub trial_days: u32,
    pub trial_predict_total: u32,
    pub trial_transform_total: u32,
    pub usage: AiUsage,
    pub plans: Vec<AiPlan>,
    pub channels: BillingChannels,
    pub store_account_tokens: Option<StoreAccountTokens>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub client_compatibility: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub adoption: Option<Value>,
}

#[derive(Deserialize, Serialize)]
pub struct StoreAccountTokens {
    pub apple: String,
    pub google: String,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AiUsage {
    pub limits: AiQuota,
    pub remaining: AiQuota,
    pub bonus: AiBonus,
    pub reset_at: String,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AiQuota {
    pub daily_predict: u32,
    pub daily_transform: u32,
    pub monthly_predict: u32,
    pub monthly_transform: u32,
}

#[derive(Deserialize, Serialize)]
pub struct AiBonus {
    pub predict: u32,
    pub transform: u32,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AiPlan {
    pub slug: String,
    pub tier: String,
    pub billing_cycle: String,
    pub price_fen: u32,
    pub daily_predict_limit: u32,
    pub monthly_predict_limit: u32,
    pub daily_transform_limit: u32,
    pub monthly_transform_limit: u32,
    pub apple_product_id: Option<String>,
    pub google_product_id: Option<String>,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct BillingChannels {
    pub lantu_wechat: bool,
    pub lantu_alipay: bool,
    pub afdian: bool,
    pub manual_qr: ManualQr,
    pub redeem_code: bool,
    pub apple_iap: bool,
    pub google_play: bool,
}

#[derive(Deserialize, Serialize)]
pub struct ManualQr {
    pub enabled: bool,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct BillingOrder {
    pub order_no: String,
    pub channel: String,
    pub amount_fen: u32,
    pub status: String,
    pub checkout_url: Option<String>,
    pub qr_code_url: Option<String>,
    pub wechat_qr_url: Option<String>,
    pub alipay_qr_url: Option<String>,
    pub instructions: Option<String>,
    pub memo: Option<String>,
    pub payer_note: Option<String>,
}

async fn request<T: DeserializeOwned>(
    core: &Core,
    method: Method,
    path: &str,
    body: Option<Value>,
) -> Result<T, CoreError> {
    let value = ApiClient::new(core, API_BASE)
        .request(method, path, body)
        .await?;
    serde_json::from_value(value)
        .map_err(|error| CoreError::Other(format!("解析 AI 服务响应失败: {error}")))
}

pub async fn fetch_ai_entitlement(core: &Core) -> Result<AiEntitlement, CoreError> {
    request(core, Method::GET, "/api/ai/entitlement", None).await
}

pub async fn claim_ai_trial(core: &Core) -> Result<AiEntitlement, CoreError> {
    request(core, Method::POST, "/api/ai/trial/claim", None).await
}

pub async fn create_billing_checkout(
    core: &Core,
    plan_slug: &str,
    channel: &str,
) -> Result<BillingOrder, CoreError> {
    request(
        core,
        Method::POST,
        "/api/billing/checkout",
        Some(json!({"planSlug": plan_slug, "channel": channel})),
    )
    .await
}

fn order_path(order_no: &str) -> Result<String, CoreError> {
    if order_no.is_empty() || !order_no.bytes().all(|byte| byte.is_ascii_alphanumeric()) {
        return Err(CoreError::Other("无效的订单编号".into()));
    }
    Ok(format!("/api/billing/orders/{order_no}"))
}

pub async fn query_billing_order(core: &Core, order_no: &str) -> Result<BillingOrder, CoreError> {
    request(core, Method::GET, &order_path(order_no)?, None).await
}

async fn confirm(core: &Core, method: Method, path: &str, body: Value) -> Result<(), CoreError> {
    #[derive(Deserialize)]
    struct Confirmation {
        ok: bool,
    }
    let response: Confirmation = request(core, method, path, Some(body)).await?;
    if !response.ok {
        return Err(CoreError::Other("支付服务未确认操作".into()));
    }
    Ok(())
}

pub async fn submit_billing_payer_note(
    core: &Core,
    order_no: &str,
    note: &str,
) -> Result<(), CoreError> {
    confirm(
        core,
        Method::PATCH,
        &order_path(order_no)?,
        json!({"payerNote": note}),
    )
    .await
}

pub async fn redeem_billing_code(core: &Core, code: &str) -> Result<(), CoreError> {
    confirm(
        core,
        Method::POST,
        "/api/billing/redeem",
        json!({"code": code}),
    )
    .await
}

pub async fn verify_apple_iap(
    core: &Core,
    signed_transaction: &str,
    plan_slug: &str,
) -> Result<(), CoreError> {
    confirm(
        core,
        Method::POST,
        "/api/billing/apple/verify",
        json!({"signedTransactionInfo": signed_transaction, "planSlug": plan_slug}),
    )
    .await
}

pub async fn verify_google_play_purchase(
    core: &Core,
    purchase_token: &str,
    product_id: &str,
    plan_slug: &str,
) -> Result<(), CoreError> {
    confirm(
        core,
        Method::POST,
        "/api/billing/google/verify",
        json!({"purchaseToken": purchase_token, "productId": product_id, "planSlug": plan_slug}),
    )
    .await
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decodes_entitlement_usage_and_available_channels() {
        let quota = json!({
            "dailyPredict": 150, "dailyTransform": 10,
            "monthlyPredict": 300, "monthlyTransform": 20
        });
        let state: AiEntitlement = serde_json::from_value(json!({
            "tier": "trial", "status": "TRIAL", "planName": "Trial", "daysRemaining": 3,
            "isUnlimited": false, "canClaimTrial": false,
            "trialDays": 3, "trialPredictTotal": 300, "trialTransformTotal": 20,
            "usage": {
                "limits": quota, "remaining": quota, "bonus": { "predict": 0, "transform": 0 },
                "resetAt": "2026-12-07T16:00:00.000Z"
            },
            "plans": [{
                "slug": "pro_monthly", "tier": "pro", "billingCycle": "monthly",
                "priceFen": 1200, "dailyPredictLimit": 100, "monthlyPredictLimit": 1000,
                "dailyTransformLimit": 10, "monthlyTransformLimit": 100,
                "appleProductId": "apple.pro.monthly", "googleProductId": "google.pro.monthly"
            }],
            "storeAccountTokens": { "apple": "apple-account", "google": "google-account" },
            "channels": {
                "lantuWechat": true, "lantuAlipay": true, "afdian": false,
                "manualQr": { "enabled": true }, "redeemCode": true,
                "appleIap": false, "googlePlay": false
            }
        }))
        .unwrap();
        assert_eq!(state.status, "TRIAL");
        assert_eq!(state.usage.remaining.monthly_transform, 20);
        assert!(state.channels.manual_qr.enabled);
        assert!(!state.can_claim_trial);
        let payload = serde_json::to_value(state).unwrap();
        assert_eq!(payload["plans"][0]["appleProductId"], "apple.pro.monthly");
        assert_eq!(payload["plans"][0]["googleProductId"], "google.pro.monthly");
        assert_eq!(payload["storeAccountTokens"]["apple"], "apple-account");
        assert_eq!(payload["storeAccountTokens"]["google"], "google-account");
    }

    #[test]
    fn order_number_is_a_single_path_segment() {
        assert_eq!(order_path("KT01").unwrap(), "/api/billing/orders/KT01");
        for invalid in ["", "..", "KT01/confirm", "KT01?other=1"] {
            assert!(order_path(invalid).is_err());
        }
    }

    #[test]
    fn decodes_manual_order_and_optional_checkout_fields() {
        let order: BillingOrder = serde_json::from_value(json!({
            "orderNo": "KT01", "channel": "MANUAL_QR", "amountFen": 600,
            "status": "PENDING", "wechatQrUrl": "https://example.com/qr", "memo": "KT01"
        }))
        .unwrap();
        assert_eq!(order.memo.as_deref(), Some("KT01"));
        assert!(order.checkout_url.is_none());
    }
}
