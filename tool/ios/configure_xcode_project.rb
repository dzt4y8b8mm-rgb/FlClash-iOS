#!/usr/bin/env ruby
# frozen_string_literal: true

require 'xcodeproj'
require 'fileutils'

ROOT_DIR = File.expand_path('../..', __dir__)
IOS_DIR = File.join(ROOT_DIR, 'ios')
PBXPROJ_PATH = File.join(IOS_DIR, 'Runner.xcodeproj')

BUNDLE_ID = ENV['FLCLASH_BUNDLE_ID']&.strip
BUNDLE_ID = 'com.follow.clash' if BUNDLE_ID.nil? || BUNDLE_ID.empty?

APP_GROUP = ENV['FLCLASH_APP_GROUP']&.strip
APP_GROUP = "group.#{BUNDLE_ID}" if APP_GROUP.nil? || APP_GROUP.empty?

TUNNEL_BUNDLE_ID = "#{BUNDLE_ID}.PacketTunnel"
MIN_IOS = ENV['IPHONEOS_DEPLOYMENT_TARGET'] || '15.0'

puts "==> Configuring Xcode project: bundle_id=#{BUNDLE_ID}, app_group=#{APP_GROUP}, min_ios=#{MIN_IOS}"

project = Xcodeproj::Project.open(PBXPROJ_PATH)
project.build_configurations.each do |config|
  config.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] = MIN_IOS
  config.build_settings['ENABLE_BITCODE'] = 'NO'
end

runner = project.targets.find { |t| t.name == 'Runner' }
raise 'Runner target not found in Runner.xcodeproj' unless runner

runner_group = project.main_group.find_subpath('Runner', true)
runner_group.set_source_tree('<group>')

def ensure_file_ref(group, path)
  existing = group.files.find { |f| f.path == path || File.basename(f.path.to_s) == File.basename(path) }
  existing || group.new_reference(path)
end

def ensure_in_sources(target, file_ref)
  return if target.source_build_phase.files_references.include?(file_ref)
  target.source_build_phase.add_file_reference(file_ref)
end

def ensure_framework_link(project, target, name)
  frameworks_group = project.frameworks_group
  path = "System/Library/Frameworks/#{name}.framework"
  ref = frameworks_group.files.find { |f| f.path == path } ||
        frameworks_group.new_reference(path, :sdk_root)
  unless target.frameworks_build_phase.files_references.include?(ref)
    target.frameworks_build_phase.add_file_reference(ref)
  end
  ref
end

# 1. Runner Swift/ObjC/C files & entitlements
scene_ref = ensure_file_ref(runner_group, 'SceneDelegate.swift')
ensure_in_sources(runner, scene_ref)
vpn_plugin_ref = ensure_file_ref(runner_group, 'IosVpnPlugin.swift')
ensure_in_sources(runner, vpn_plugin_ref)
sys_dns_ref = ensure_file_ref(runner_group, 'SystemDnsHelper.c')
ensure_in_sources(runner, sys_dns_ref)
ensure_file_ref(runner_group, 'ConcordBridge.h')
ensure_file_ref(runner_group, 'Runner.entitlements')

# 2. Concord.framework reference (embedded once in Runner.app/Frameworks, linked by both targets)
frameworks_group = project.frameworks_group
concord_ref = frameworks_group.files.find { |f| f.path == 'Frameworks/Concord.framework' } ||
              frameworks_group.new_reference('Frameworks/Concord.framework', :project)
concord_ref.last_known_file_type = 'wrapper.framework'

unless runner.frameworks_build_phase.files_references.include?(concord_ref)
  runner.frameworks_build_phase.add_file_reference(concord_ref)
end
ensure_framework_link(project, runner, 'NetworkExtension')
ensure_framework_link(project, runner, 'Network')

embed_frameworks_phase = runner.copy_files_build_phases.find { |p| p.name == 'Embed Frameworks' }
unless embed_frameworks_phase
  embed_frameworks_phase = runner.new_copy_files_build_phase('Embed Frameworks')
  embed_frameworks_phase.dst_subfolder_spec = '10' # Frameworks
end
unless embed_frameworks_phase.files_references.include?(concord_ref)
  bf = embed_frameworks_phase.add_file_reference(concord_ref)
  bf.settings = { 'ATTRIBUTES' => ['RemoveHeadersOnCopy'] }
end

# 3. Runner build settings
runner.build_configurations.each do |config|
  bs = config.build_settings
  bs['PRODUCT_BUNDLE_IDENTIFIER'] = BUNDLE_ID
  bs['FLCLASH_APP_GROUP'] = APP_GROUP
  bs['IPHONEOS_DEPLOYMENT_TARGET'] = MIN_IOS
  bs['SWIFT_VERSION'] = '5.0'
  bs['SWIFT_OBJC_BRIDGING_HEADER'] = 'Runner/Runner-Bridging-Header.h'
  bs['CODE_SIGN_ENTITLEMENTS'] = 'Runner/Runner.entitlements'
  bs['FRAMEWORK_SEARCH_PATHS'] = ['$(inherited)', '$(PROJECT_DIR)/Frameworks']
  bs['LD_RUNPATH_SEARCH_PATHS'] = ['$(inherited)', '@executable_path/Frameworks']
  bs['OTHER_LDFLAGS'] = ['$(inherited)', '-lresolv']
  bs['TARGETED_DEVICE_FAMILY'] = '1,2'
  bs['ENABLE_BITCODE'] = 'NO'
  bs['ENABLE_USER_SCRIPT_SANDBOXING'] = 'NO'
  bs['DEVELOPMENT_TEAM'] = ''
  bs['CODE_SIGN_STYLE'] = 'Manual'
  bs['CODE_SIGN_IDENTITY'] = ''
  bs['CODE_SIGNING_ALLOWED'] = 'NO'
  bs['CODE_SIGNING_REQUIRED'] = 'NO'
  bs['PROVISIONING_PROFILE_SPECIFIER'] = ''
end

# 4. PacketTunnel App Extension target
tunnel = project.targets.find { |t| t.name == 'PacketTunnel' }
if tunnel.nil?
  tunnel = project.new_target(:app_extension, 'PacketTunnel', :ios, MIN_IOS)
end

# Ensure PacketTunnel inherits Flutter build name/number from Generated.xcconfig via Flutter/*.xcconfig
runner_configs_by_name = runner.build_configurations.each_with_object({}) { |c, h| h[c.name] = c }
runner.build_configurations.each do |rc|
  unless tunnel.build_configurations.any? { |tc| tc.name == rc.name }
    tc = project.new(Xcodeproj::Project::Object::XCBuildConfiguration)
    tc.name = rc.name
    tunnel.build_configuration_list.build_configurations << tc
  end
end

# Add PacketTunnel source files
tunnel_group = project.main_group.find_subpath('PacketTunnel', true)
tunnel_group.set_source_tree('<group>')
tunnel_group.path = 'PacketTunnel'

%w[
  PacketTunnelProvider.swift
  ConcordClient.swift
  TunSettingsBuilder.swift
  UtunHelper.c
].each do |fname|
  ref = ensure_file_ref(tunnel_group, fname)
  ensure_in_sources(tunnel, ref)
end

%w[
  UtunHelper.h
  PacketTunnel-Bridging-Header.h
  Info.plist
  PacketTunnel.entitlements
].each do |fname|
  ensure_file_ref(tunnel_group, fname)
end

# Link Concord.framework and Apple system frameworks into PacketTunnel
unless tunnel.frameworks_build_phase.files_references.include?(concord_ref)
  tunnel.frameworks_build_phase.add_file_reference(concord_ref)
end
%w[NetworkExtension Network Security SystemConfiguration].each do |fw|
  ensure_framework_link(project, tunnel, fw)
end

flutter_group = project.main_group.find_subpath('Flutter', false)
generated_xcconfig = flutter_group&.files&.find { |f| File.basename(f.path.to_s) == 'Generated.xcconfig' }

tunnel.build_configurations.each do |config|
  config.base_configuration_reference = generated_xcconfig if generated_xcconfig
  bs = config.build_settings
  bs['PRODUCT_NAME'] = '$(TARGET_NAME)'
  bs['PRODUCT_BUNDLE_IDENTIFIER'] = TUNNEL_BUNDLE_ID
  bs['FLCLASH_APP_GROUP'] = APP_GROUP
  bs['IPHONEOS_DEPLOYMENT_TARGET'] = MIN_IOS
  bs['SWIFT_VERSION'] = '5.0'
  bs['SWIFT_OBJC_BRIDGING_HEADER'] = 'PacketTunnel/PacketTunnel-Bridging-Header.h'
  bs['INFOPLIST_FILE'] = 'PacketTunnel/Info.plist'
  bs['GENERATE_INFOPLIST_FILE'] = 'NO'
  bs['CODE_SIGN_ENTITLEMENTS'] = 'PacketTunnel/PacketTunnel.entitlements'
  bs['APPLICATION_EXTENSION_API_ONLY'] = 'YES'
  bs['SKIP_INSTALL'] = 'YES'
  bs['WRAPPER_EXTENSION'] = 'appex'
  bs['ENABLE_USER_SCRIPT_SANDBOXING'] = 'NO'
  bs['FRAMEWORK_SEARCH_PATHS'] = ['$(inherited)', '$(PROJECT_DIR)/Frameworks']
  bs['LD_RUNPATH_SEARCH_PATHS'] = ['$(inherited)', '@executable_path/Frameworks', '@executable_path/../../Frameworks']
  bs['OTHER_LDFLAGS'] = ['$(inherited)', '-lresolv']
  bs['TARGETED_DEVICE_FAMILY'] = '1,2'
  bs['ENABLE_BITCODE'] = 'NO'
  bs['ENABLE_USER_SCRIPT_SANDBOXING'] = 'NO'
  bs['DEVELOPMENT_TEAM'] = ''
  bs['CODE_SIGN_STYLE'] = 'Manual'
  bs['CODE_SIGN_IDENTITY'] = ''
  bs['CODE_SIGNING_ALLOWED'] = 'NO'
  bs['CODE_SIGNING_REQUIRED'] = 'NO'
  bs['PROVISIONING_PROFILE_SPECIFIER'] = ''
  bs['CLANG_ENABLE_MODULES'] = 'YES'
  bs['SWIFT_OPTIMIZATION_LEVEL'] = config.name == 'Debug' ? '-Onone' : '-O'
end

# 5. Wire Runner -> PacketTunnel dependency & Embed Foundation Extensions
unless runner.dependencies.any? { |d| d.target == tunnel }
  runner.add_dependency(tunnel)
end

embed_ext_phase = runner.copy_files_build_phases.find { |p| p.name == 'Embed Foundation Extensions' }
unless embed_ext_phase
  embed_ext_phase = runner.new_copy_files_build_phase('Embed Foundation Extensions')
  embed_ext_phase.dst_subfolder_spec = '13' # PlugIns
end
unless embed_ext_phase.files_references.include?(tunnel.product_reference)
  bf = embed_ext_phase.add_file_reference(tunnel.product_reference)
  bf.settings = { 'ATTRIBUTES' => ['RemoveHeadersOnCopy'] }
end

# Xcode 15+/26 dependency-cycle fix (flutter/flutter#131144):
# ProcessInfoPlistFile depends on embedded app extensions, while Flutter's
# "Thin Binary" script phase takes Info.plist as an input. Placing
# "Embed Frameworks" and "Embed Foundation Extensions" strictly BEFORE
# "Thin Binary" breaks the build-phase cycle cleanly.
if runner.build_phases.any? { |p| p.respond_to?(:name) && p.name == 'Thin Binary' }
  [embed_frameworks_phase, embed_ext_phase].each do |phase|
    thin_idx = runner.build_phases.index { |p| p.respond_to?(:name) && p.name == 'Thin Binary' }
    cur_idx = runner.build_phases.index(phase)
    if thin_idx && cur_idx && cur_idx > thin_idx
      runner.build_phases.delete(phase)
      thin_idx = runner.build_phases.index { |p| p.respond_to?(:name) && p.name == 'Thin Binary' }
      runner.build_phases.insert(thin_idx, phase)
    end
  end
end
puts "==> Runner build phases: #{runner.build_phases.map(&:display_name).join(' -> ')}"

project.save
puts '==> Saved Runner.xcodeproj successfully'

# 6. Write clean Podfile targeting iOS 15.0 with unsigned build settings
podfile_path = File.join(IOS_DIR, 'Podfile')
podfile_content = <<~RUBY
  platform :ios, '#{MIN_IOS}'

  ENV['COCOAPODS_DISABLE_STATS'] = 'true'

  project 'Runner', {
    'Debug' => :debug,
    'Profile' => :release,
    'Release' => :release,
  }

  def flutter_root
    generated_xcode_build_settings_path = File.expand_path(File.join('..', 'Flutter', 'Generated.xcconfig'), __FILE__)
    unless File.exist?(generated_xcode_build_settings_path)
      raise "\#{generated_xcode_build_settings_path} must exist. If you're running pod install manually, make sure flutter pub get is executed first"
    end

    File.foreach(generated_xcode_build_settings_path) do |line|
      matches = line.match(/FLUTTER_ROOT\\=(.*)/)
      return matches[1].strip if matches
    end
    raise "FLUTTER_ROOT not found in \#{generated_xcode_build_settings_path}. Try deleting Generated.xcconfig, then run flutter pub get"
  end

  require File.expand_path(File.join('packages', 'flutter_tools', 'bin', 'podhelper'), flutter_root)

  flutter_ios_podfile_setup

  target 'Runner' do
    use_frameworks!
    flutter_install_all_ios_pods File.dirname(File.realpath(__FILE__))
  end

  post_install do |installer|
    installer.pods_project.targets.each do |target|
      flutter_additional_ios_build_settings(target)
      target.build_configurations.each do |config|
        config.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] = '#{MIN_IOS}'
        config.build_settings['CODE_SIGNING_ALLOWED'] = 'NO'
        config.build_settings['CODE_SIGNING_REQUIRED'] = 'NO'
        config.build_settings['CODE_SIGNING_IDENTITY'] = ''
        config.build_settings['EXPANDED_CODE_SIGN_IDENTITY'] = ''
        config.build_settings['ENABLE_BITCODE'] = 'NO'
      end
    end
  end
RUBY

File.write(podfile_path, podfile_content)
puts "==> Wrote #{podfile_path}"
