Pod::Spec.new do |s|
  s.name             = 'location_multishot_capture'
  s.version          = '1.0.0'
  s.summary          = 'Native multi-shot camera capture with location validation.'
  s.description      = <<-DESC
Flutter plugin that opens a native camera multi-shot capture session with
optional per-photo location validation.
                       DESC
  s.homepage         = 'https://github.com/baothg/location-multishot-capture'
  s.license          = { :type => 'MIT' }
  s.author           = { 'thgbao' => 'thgbao@example.com' }
  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*.{swift,h,m}'
  s.public_header_files = 'Classes/**/*.h'
  s.dependency 'Flutter'
  s.platform = :ios, '13.0'
  s.swift_version = '5.0'
end
