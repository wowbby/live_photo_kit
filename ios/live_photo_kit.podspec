Pod::Spec.new do |s|
  s.name             = 'live_photo_kit'
  s.version          = '0.1.0'
  s.summary          = 'Native Live Photo resources, preview and export for Flutter.'
  s.description      = s.summary
  s.homepage         = 'https://github.com/wowbby/live_photo_kit'
  s.license          = { :type => 'Proprietary' }
  s.author           = 'wowbby'
  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*'
  s.dependency 'Flutter'
  s.platform         = :ios, '15.0'
  s.swift_version    = '5.0'
  s.frameworks       = 'Photos', 'PhotosUI', 'AVFoundation', 'ImageIO', 'UniformTypeIdentifiers'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES' }
end
