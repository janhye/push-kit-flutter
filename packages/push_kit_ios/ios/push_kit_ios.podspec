#
# To learn more about a Podspec see http://guides.cocoapods.org/syntax/podspec.html.
# Run `pod lib lint push_kit_ios.podspec` to validate before publishing.
#
Pod::Spec.new do |s|
  s.name             = 'push_kit_ios'
  s.version          = '0.10.0'
  s.summary          = 'APNs-based iOS implementation for push_kit.'
  s.description      = <<-DESC
Reusable APNs bridge for the push_kit federated plugin.
                       DESC
  s.homepage         = 'https://chinasky.com'
  s.license          = { :file => '../LICENSE' }
  s.author           = { 'China Sky' => 'engineering@chinasky.com' }
  s.source           = { :path => '.' }
  s.source_files = 'push_kit_ios/Sources/push_kit_ios/**/*'
  s.dependency 'Flutter'
  s.platform = :ios, '13.0'

  # Flutter.framework does not contain a i386 slice.
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386' }
  s.swift_version = '5.0'

  s.resource_bundles = {'push_kit_ios_privacy' => ['push_kit_ios/Sources/push_kit_ios/PrivacyInfo.xcprivacy']}
end
