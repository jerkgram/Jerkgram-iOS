load("@build_bazel_rules_apple//apple:resources.bzl", "apple_resource_bundle")
load("//build-system/bazel-utils:plist_fragment.bzl", "plist_fragment")

load(
    "@build_bazel_rules_apple//apple:apple.bzl",
    "apple_dynamic_xcframework_import",
    "apple_static_xcframework_import",
    "apple_dynamic_framework_import",
)

apple_static_xcframework_import(
    name = "RecaptchaEnterprise",
    xcframework_imports = glob(["RecaptchaEnterprise.xcframework/**"]),
    features = [
    ],
    visibility = [
        "//visibility:public",
    ],
)

# Preserve the vendor-provided manifest when its library is linked statically.
# Do not modify or merge the SDK's declarations into an incomplete app policy.
plist_fragment(
    name = "RecaptchaEnterprisePrivacyInfoPlist",
    extension = "plist",
    template = """
    <key>CFBundleIdentifier</key>
    <string>org.telegram.vendor.RecaptchaEnterprisePrivacy</string>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleName</key>
    <string>RecaptchaEnterprisePrivacy</string>
    """,
)

apple_resource_bundle(
    name = "RecaptchaEnterprisePrivacyBundle",
    infoplists = [":RecaptchaEnterprisePrivacyInfoPlist"],
    resources = ["RecaptchaEnterprise.xcframework/ios-arm64_arm64e/RecaptchaEnterprise.framework/PrivacyInfo.xcprivacy"],
    visibility = ["//visibility:public"],
)
