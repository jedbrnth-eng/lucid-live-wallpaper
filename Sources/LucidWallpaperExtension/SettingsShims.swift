// Copyright (c) 2026 Jed Brown
// SPDX-License-Identifier: GPL-3.0-only
// Part of Lucid: https://github.com/jedbrnth-eng/lucid-live-wallpaper
//
// The tile Lucid shows in System Settings > Wallpaper. WallpaperAgent decodes these view models with Swift
// Codable keys, so the shapes below mirror Apple's private WallpaperTypes; they are archived under the real key
// and then re-classed to WallpaperSettingsViewModelsXPC, which is looked up at run time.
//
// Adapted (cut down to one group and one tile) from Phosphene, PhospheneExtension/CodableShims.swift and
// PhospheneExtension/SettingsProvider.swift — https://github.com/kageroumado/phosphene
// (commit 9ecb15285555326b25d76d1d54ee166b3d5b153c).
//
// MIT License
//
// Copyright (c) 2026 kageroumado
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.
import Foundation
import ObjectiveC

struct SettingsViewModels: Codable { var desktop: SettingsViewModel?; var screenSaver: SettingsViewModel? }
struct SettingsViewModel: Codable { var groups: [SettingsGroup]; var refreshPolicy: RefreshPolicy; var isModificationDisabled: Bool }
struct SettingsGroup: Codable {
    var id: GroupID
    var items: [SettingsItem]
    var localizedName: String
    var disposability: Disposability
    var sortOrder: Int
    var sortID: GroupSortID?
    var allChoiceID: ChoiceID?
    var shouldHideItemLabels: Bool?
    var contextMenu: ContextMenu?
    var thumbnail: Data?
}
struct GroupID: Codable { var id: String }
struct GroupSortID: Codable { var id: String }
struct ChoiceID: Codable { var id: String; var descriptor: ChoiceIDDescriptor }
struct ChoiceIDDescriptor: Codable { var provider: ChoiceProviderID; var identifier: String; var files: [URL]; var configuration: Data }
struct SettingsItem: Codable {
    var id: ChoiceID
    var localizedName: String
    var thumbnail: Thumbnail
    var choice: ChoiceDescriptor
    var contentBadge: ContentBadge
    var showInTopLevel: Bool
    var sortOrder: Int
    var disposability: Disposability
    var contextMenu: ContextMenu?
}
struct ChoiceDescriptor: Codable {
    var id: ChoiceID
    var provider: ChoiceProviderID
    var identifier: String
    var name: String?
    var localizedDescription: String
    var thumbnail: Thumbnail
    var isDownloaded: Bool
    var options: [WallpaperOption]
}
struct ContextMenu: Codable { var items: [ContextMenuItem] }
struct ContextMenuItem: Codable { var id: ContextMenuItemID; var localizedTitle: String; var isDestructive: Bool }
struct ContextMenuItemID: Codable { var id: String }
enum EmptyCodingKeys: CodingKey {}

/// Swift enums with no payload encode as `{ "<case>": {} }`.
private func encodeBareCase(_ name: String, to encoder: Encoder) {
    struct K: CodingKey { var stringValue: String; init(stringValue: String) { self.stringValue = stringValue }; var intValue: Int? { nil }; init?(intValue: Int) { nil } }
    var c = encoder.container(keyedBy: K.self)
    _ = c.nestedContainer(keyedBy: EmptyCodingKeys.self, forKey: K(stringValue: name))
}

enum Disposability: Codable {
    case none, removable, purgeable
    func encode(to encoder: Encoder) throws { encodeBareCase("\(self)", to: encoder) }
    init(from decoder: Decoder) throws { self = .none }
}
enum ContentBadge: Codable {
    case none, video, dynamic
    func encode(to encoder: Encoder) throws { encodeBareCase("\(self)", to: encoder) }
    init(from decoder: Decoder) throws { self = .none }
}
enum RefreshPolicy: Codable {
    case `default`
    func encode(to encoder: Encoder) throws { encodeBareCase("default", to: encoder) }
    init(from decoder: Decoder) throws { self = .default }
}
/// WallpaperThumbnail: only `.image(url:)` is used here.
enum Thumbnail: Codable {
    case image(url: URL)
    private enum CodingKeys: String, CodingKey { case image }
    private enum ImageKeys: String, CodingKey { case url }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self { case let .image(url): var n = c.nestedContainer(keyedBy: ImageKeys.self, forKey: .image); try n.encode(url, forKey: .url) }
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self = .image(url: try c.nestedContainer(keyedBy: ImageKeys.self, forKey: .image).decode(URL.self, forKey: .url))
    }
}
/// Per-choice options (none for Lucid's tile).
enum WallpaperOption: Codable {
    func encode(to encoder: Encoder) throws {}
    init(from decoder: Decoder) throws { throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "unused")) }
}
struct ChoiceProviderID: Codable {
    var rawValue: String
    init(rawValue: String) { self.rawValue = rawValue }
    func encode(to encoder: Encoder) throws { var c = encoder.singleValueContainer(); try c.encode(rawValue) }
    init(from decoder: Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }
}

/// Archives like the real WallpaperSettingsViewModelsXPC (one Codable value under its key).
@objc(LucidShimViewModelsXPC) final class ShimViewModelsXPC: NSObject, NSSecureCoding {
    static var supportsSecureCoding: Bool { true }
    let value: SettingsViewModels
    init(value: SettingsViewModels) { self.value = value }
    required init?(coder: NSCoder) { return nil }
    func encode(with coder: NSCoder) {
        guard let a = coder as? NSKeyedArchiver else { return }
        do { try a.encodeEncodable(value, forKey: "WallpaperSettingsViewModels") } catch { extLog("settings encode error: \(error)") }
    }
}

enum Tiles {
    static let choiceKey = "lucid-current"

    /// One group, one tile: "Lucid wallpaper" (whatever is set in Lucid).
    static func viewModels(bundleID: String, thumbnail: URL) -> AnyObject? {
        let cid = ChoiceID(id: choiceKey, descriptor: ChoiceIDDescriptor(provider: ChoiceProviderID(rawValue: bundleID), identifier: choiceKey,
                                                                           files: [], configuration: Data(choiceKey.utf8)))
        let name = "Lucid wallpaper"
        let item = SettingsItem(
            id: cid, localizedName: name, thumbnail: .image(url: thumbnail),
            choice: ChoiceDescriptor(id: cid, provider: ChoiceProviderID(rawValue: bundleID), identifier: choiceKey, name: name,
                                     localizedDescription: "Plays the wallpaper you set in Lucid on the Lock Screen",
                                     thumbnail: .image(url: thumbnail), isDownloaded: true, options: []),
            contentBadge: .video, showInTopLevel: true, sortOrder: 0, disposability: .none, contextMenu: nil)
        let group = SettingsGroup(id: GroupID(id: "lucid"), items: [item], localizedName: "Lucid (experimental)", disposability: .none,
                                  sortOrder: -50, sortID: GroupSortID(id: "com.apple.wallpaper.aerials"), allChoiceID: nil,
                                  shouldHideItemLabels: false, contextMenu: nil, thumbnail: nil)
        let vm = SettingsViewModel(groups: [group], refreshPolicy: .default, isModificationDisabled: false)
        return remap(SettingsViewModels(desktop: vm, screenSaver: vm))
    }

    static func empty() -> AnyObject? {
        remap(SettingsViewModels(desktop: SettingsViewModel(groups: [], refreshPolicy: .default, isModificationDisabled: false), screenSaver: nil))
    }

    /// Archive the shim, then decode it as Apple's class (found by name, so nothing private is linked).
    private static func remap(_ v: SettingsViewModels) -> AnyObject? {
        guard let real = objc_getClass("WallpaperSettingsViewModelsXPC") as? AnyClass,
              let data = try? NSKeyedArchiver.archivedData(withRootObject: ShimViewModelsXPC(value: v), requiringSecureCoding: false),
              let u = try? NSKeyedUnarchiver(forReadingFrom: data) else { extLog("settings remap: class or archive missing"); return nil }
        u.requiresSecureCoding = false
        u.decodingFailurePolicy = .setErrorAndReturn
        u.setClass(real, forClassName: "LucidShimViewModelsXPC")
        let r = u.decodeObject(forKey: NSKeyedArchiveRootObjectKey)
        if let e = u.error { extLog("settings remap error: \(e)") }
        u.finishDecoding()
        return r as AnyObject?
    }
}
