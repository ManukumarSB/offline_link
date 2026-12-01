#
# To learn more about a Podspec see http://guides.cocoapods.org/syntax/podspec.html.
# Run `pod lib lint offline_link.podspec` to validate before publishing.
#
Pod::Spec.new do |s|
  s.name             = 'offline_link'
  s.version          = '0.0.1'
  s.summary          = 'Connect nearby phones with no internet over Wi-Fi Aware, the local network or Bluetooth LE, behind one API. Works on iPhone and Android.'
  s.description      = <<-DESC
Connect nearby phones with no internet over Wi-Fi Aware, the local network or Bluetooth LE, behind one API. Works on iPhone and Android.
                       DESC
  s.homepage         = 'https://github.com/ManukumarSB/offline_link'
  s.license          = { :file => '../LICENSE' }
  s.author           = { 'Manukumar S B' => 'manukumar.cs.geck@gmail.com' }
  s.source           = { :path => '.' }
  s.source_files = 'Classes/**/*'
  s.dependency 'Flutter'
  s.platform = :ios, '13.0'

  # Flutter.framework does not contain a i386 slice.
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386' }
  s.swift_version = '5.0'

  # If your plugin requires a privacy manifest, for example if it uses any
  # required reason APIs, update the PrivacyInfo.xcprivacy file to describe your
  # plugin's privacy impact, and then uncomment this line. For more information,
  # see https://developer.apple.com/documentation/bundleresources/privacy_manifest_files
  # s.resource_bundles = {'offline_link_privacy' => ['Resources/PrivacyInfo.xcprivacy']}
end
