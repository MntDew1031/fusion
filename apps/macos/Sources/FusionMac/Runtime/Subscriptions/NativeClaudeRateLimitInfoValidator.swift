import Foundation

/// Advisory metadata only. Callers retain envelope, ownership, replay and output-budget checks.
enum NativeClaudeRateLimitInfoValidator {
    static func accepts(_ info: [String: Any], profile: NativeClaudeProtocolProfile) -> Bool {
        let candidate = profile.isCandidate
        var enums: [String: Set<String>] = [
            "status": ["allowed", "allowed_warning", "rejected"],
            "overageStatus": ["allowed", "allowed_warning", "rejected"],
            "rateLimitType": ["five_hour", "seven_day", "seven_day_opus", "seven_day_sonnet", "overage"],
            "overageDisabledReason": ["overage_not_provisioned", "org_level_disabled", "org_level_disabled_until",
                "out_of_credits", "seat_tier_level_disabled", "member_level_disabled", "seat_tier_zero_credit_limit",
                "group_zero_credit_limit", "member_zero_credit_limit", "org_service_level_disabled",
                "no_limits_configured", "fetch_error", "unknown"]
        ]
        var booleans: Set<String> = ["isUsingOverage"]
        let numbers: Set<String> = ["resetsAt", "utilization", "overageResetsAt", "surpassedThreshold"]
        var objects = Set<String>()
        if candidate {
            enums["rateLimitType"]?.insert("seven_day_overage_included")
            enums["limitScope"] = ["service", "channel", "group_pool"]
            enums["errorCode"] = ["credits_required"]
            booleans.formUnion(["overageInUse", "overageEnabled", "rateLimitGraceActive",
                                "canUserPurchaseCredits", "hasChargeableSavedPaymentMethod"])
            objects = ["unifiedWindows", "overagePeriodMonthly", "overagePeriodChannel"]
            if profile.isAtLeast318 { objects.formUnion(["usageCreditOffer", "adminRequestOffer"]) }
        }
        let allowed = Set(enums.keys).union(booleans).union(numbers).union(objects)
        guard info["status"] != nil, keys(info, within: allowed) else { return false }
        for (name, values) in enums where info[name] != nil {
            guard let value = info[name] as? String, values.contains(value) else { return false }
        }
        for name in booleans where info[name] != nil {
            guard let value = info[name] as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return false }
        }
        for name in numbers where info[name] != nil {
            let integer = candidate && (name == "resetsAt" || name == "overageResetsAt")
            guard number(info[name], integer: integer) else { return false }
        }
        if let value = info["unifiedWindows"] {
            guard let windows = value as? [String: Any],
                  keys(windows, within: ["five_hour", "seven_day", "seven_day_overage_included"]) else { return false }
            // 2.1.318 may add a window's own status and threshold.
            let windowKeys: Set<String> = profile.isAtLeast318
                ? ["utilization", "resetsAt", "status", "surpassedThreshold"] : ["utilization", "resetsAt"]
            for value in windows.values {
                guard let window = value as? [String: Any], keys(window, within: windowKeys),
                      number(window["utilization"]), number(window["resetsAt"], integer: true),
                      window["status"] == nil || enums["status"]?.contains(window["status"] as? String ?? "") == true,
                      window["surpassedThreshold"] == nil || number(window["surpassedThreshold"]) else { return false }
            }
        }
        if let value = info["usageCreditOffer"] {
            guard let offer = value as? [String: Any], Set(offer.keys) == ["kind", "headlinePct", "daysLeft", "label"],
                  ["pct_off", "extra_credit"].contains(offer["kind"] as? String ?? ""),
                  number(offer["headlinePct"], integer: true), number(offer["daysLeft"], integer: true),
                  offer["label"] is String else { return false }
        }
        if let value = info["adminRequestOffer"] {
            guard let offer = value as? [String: Any],
                  keys(offer, within: ["state", "label", "doneLabel", "confirm", "confirmPrompt", "lastFileFailed", "revision"]),
                  ["can_ask", "pending", "sending", "sent"].contains(offer["state"] as? String ?? ""),
                  offer["label"] is String, offer["doneLabel"] is String, offer["confirmPrompt"] is String,
                  boolean(offer["confirm"]), offer["lastFileFailed"] == nil || boolean(offer["lastFileFailed"]),
                  offer["revision"] == nil || number(offer["revision"], integer: true) else { return false }
        }
        for name in ["overagePeriodMonthly", "overagePeriodChannel"] where info[name] != nil {
            guard let period = info[name] as? [String: Any],
                  keys(period, within: ["utilization"]), period.count == 1,
                  number(period["utilization"]) else { return false }
        }
        return true
    }

    private static func boolean(_ value: Any?) -> Bool {
        guard let value = value as? NSNumber else { return false }
        return CFGetTypeID(value) == CFBooleanGetTypeID()
    }

    private static func keys(_ object: [String: Any], within allowed: Set<String>) -> Bool {
        object.keys.allSatisfy { $0.utf8.allSatisfy { $0 < 128 } && allowed.contains($0) }
    }

    private static func number(_ value: Any?, integer: Bool = false) -> Bool {
        guard let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
              value.doubleValue.isFinite else { return false }
        return !integer || (value.doubleValue.rounded(.towardZero) == value.doubleValue &&
                            abs(value.doubleValue) <= 9_007_199_254_740_991)
    }
}
