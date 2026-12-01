Pod::Spec.new do |s|
  s.name             = 'offline_link'
  s.version          = '0.1.0'
  s.summary          = 'Connect nearby phones with no internet over Wi-Fi Aware, the local network or Bluetooth LE.'
  s.description      = <<-DESC
Find nearby phones and exchange messages with no internet, over Wi-Fi Aware,
the local network (Bonjour) or Bluetooth LE, behind one Flutter API.
                       DESC
  s.homepage         = 'https://github.com/ManukumarSB/offline_link'
  s.license          = { :file => '../LICENSE' }
  s.author           = { 'Manukumar S B' => 'manukumar.cs.geck@gmail.com' }
  s.source           = { :path => '.' }
  s.source_files     = 'offline_link/Sources/offline_link/**/*.swift'
  s.resource_bundles = { 'offline_link_privacy' => ['offline_link/Sources/offline_link/PrivacyInfo.xcprivacy'] }
  s.dependency 'Flutter'
  s.platform         = :ios, '13.0'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386' }
  s.swift_version    = '5.0'
end
