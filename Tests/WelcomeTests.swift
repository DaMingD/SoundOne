import XCTest

@MainActor final class WelcomeTests: XCTestCase {
  func launch(webTimeout: Bool = false, dailyArtwork: Bool = false) -> XCUIApplication {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchEnvironment["MUSIC_TEST_SUITE"] = "MusicUITest." + UUID().uuidString
    app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
    if webTimeout { app.launchEnvironment["TEST_WEB_TIMEOUT"] = "1" }
    if dailyArtwork { app.launchEnvironment["TEST_DAILY_ARTWORK"] = "1" }
    app.launch()
    return app
  }
  func openProfile(_ app: XCUIApplication) {
    XCTAssertTrue(app.buttons["个人中心"].waitForExistence(timeout: 5))
    app.buttons["个人中心"].tap()
    XCTAssertTrue(app.buttons["storage"].waitForExistence(timeout: 5))
  }
  func testWebTimeoutRecovery() {
    let app = launch(webTimeout: true)
    // Signed out, the NetEase entry opens phone sign-in directly.
    app.buttons["openCloud"].tap()
    let retry = app.buttons["重新打开登录页"]
    XCTAssertTrue(retry.waitForExistence(timeout: 6))
    XCTAssertTrue(app.staticTexts["登录页已超时，请重新打开登录页"].exists)
    retry.tap()
    XCTAssertTrue(app.buttons["改用扫码登录"].waitForExistence(timeout: 5))
    app.buttons["改用扫码登录"].tap()
    XCTAssertTrue(app.buttons["cloudWebEntry"].waitForExistence(timeout: 5))
  }

  func testPhoneFirst() {
    let app = launch()
    XCTAssertTrue(app.buttons["openQQ"].waitForExistence(timeout: 5))
    app.buttons["openCloud"].tap()
    XCTAssertTrue(app.navigationBars.buttons["扫码登录"].waitForExistence(timeout: 6))
    XCTAssertTrue(app.webViews.buttons["手机号登录"].waitForExistence(timeout: 20))
    XCTAssertFalse(app.staticTexts["等待扫码"].exists)
  }
  func testHomeAvatarWithDailyArtwork() {
    let app = launch(dailyArtwork: true)
    app.buttons["skip"].tap()
    let avatar = app.buttons["个人中心"]
    XCTAssertTrue(avatar.waitForExistence(timeout: 5))
    // Tap its physical center even if a neighboring link overlaps it.
    avatar.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    XCTAssertTrue(app.buttons["storage"].waitForExistence(timeout: 4))
    app.buttons["close"].tap()
    app.buttons["dailyCollection"].tap()
    XCTAssertTrue(app.navigationBars["每日推荐"].waitForExistence(timeout: 4))
  }

  func testGuestCollections() {
    let app = launch()
    app.buttons["skip"].tap()
    let daily = app.buttons["dailyCollection"]
    XCTAssertFalse(app.staticTexts["最近播放"].exists)
    XCTAssertTrue(app.staticTexts["此刻听点"].waitForExistence(timeout: 5))
    XCTAssertTrue(daily.waitForExistence(timeout: 5))
    daily.tap()
    XCTAssertTrue(app.navigationBars["每日推荐"].waitForExistence(timeout: 4))
    app.segmentedControls.buttons["风格推荐"].tap()
    XCTAssertTrue(app.buttons["民谣"].waitForExistence(timeout: 3))
    app.segmentedControls.buttons["默认推荐"].tap()
    XCTAssertTrue(app.buttons["connectMusic"].waitForExistence(timeout: 3))
    app.navigationBars.buttons.firstMatch.tap()
    app.buttons["heartMode"].tap()
    XCTAssertTrue(app.buttons["radioChannels"].waitForExistence(timeout: 5))
    XCTAssertTrue(app.tabBars.buttons["漫游"].isSelected)
    XCTAssertTrue(app.buttons["connectMusic"].exists)
    XCTAssertFalse(app.buttons["openQQ"].exists)
  }

  func testGuest() {
    let app = launch()
    XCTAssertFalse(app.buttons["continue"].exists)
    XCTAssertFalse(app.buttons["connect-1"].exists)
    app.buttons["skip"].tap()
    openProfile(app)
    XCTAssertTrue(app.staticTexts["未登录"].exists)
  }
}
extension WelcomeTests {
  func testMainNavigation() {
    let app = launch()
    app.buttons["skip"].tap()
    let tabs = app.tabBars.buttons
    // Nothing has played yet, so no leftover demo song sits in the mini player.
    XCTAssertFalse(app.buttons["miniPlayer"].exists)
    tabs["新发现"].tap()
    let feature = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'feature-'"))
      .firstMatch
    XCTAssertTrue(feature.waitForExistence(timeout: 25))
    feature.tap()
    XCTAssertTrue(app.buttons["playAll"].waitForExistence(timeout: 25))
    app.navigationBars.buttons.firstMatch.tap()
    tabs["漫游"].tap()
    XCTAssertTrue(app.buttons["connectMusic"].waitForExistence(timeout: 5))
    tabs["资料库"].tap()
    for id in [0, 1] {
      XCTAssertTrue(app.buttons["library-\(id)"].waitForExistence(timeout: 3))
    }
    XCTAssertFalse(app.buttons["editPins"].exists)
    XCTAssertTrue(app.buttons["connectMusic"].exists)
    XCTAssertFalse(app.buttons["openQQ"].exists)
  }
}

extension WelcomeTests {
  func testSearchDetails() {
    let app = launch()
    app.buttons["skip"].tap()
    app.tabBars.buttons.element(boundBy: 4).tap()
    XCTAssertFalse(app.buttons["openCloud"].exists)
    let hot = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'suggest-'"))
      .firstMatch
    XCTAssertTrue(hot.waitForExistence(timeout: 25))
    snapshot("热门搜索", app)
    let field = app.textFields["searchInput"]
    field.tap()
    field.typeText("周杰伦")
    XCTAssertTrue(app.buttons["hint-周杰伦"].waitForExistence(timeout: 25))
    field.typeText("\n")
    let artist = app.buttons["artist-周杰伦"]
    XCTAssertTrue(artist.waitForExistence(timeout: 25))
    snapshot("搜索结果", app)
    artist.tap()
    XCTAssertTrue(app.buttons["playAll"].waitForExistence(timeout: 25))
    snapshot("艺人", app)
    app.navigationBars.buttons.firstMatch.tap()
    app.buttons["scope-歌曲"].tap()
    let song = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'song-'")).firstMatch
    XCTAssertTrue(song.waitForExistence(timeout: 25))
    app.buttons["scope-专辑"].tap()
    let album = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'cloudAlbum-'"))
      .firstMatch
    XCTAssertTrue(album.waitForExistence(timeout: 25))
    album.tap()
    XCTAssertTrue(app.buttons["playAll"].waitForExistence(timeout: 25))
    app.terminate()
    app.launch()
    app.tabBars.buttons.element(boundBy: 4).tap()
    XCTAssertTrue(app.buttons["history-周杰伦"].waitForExistence(timeout: 4))
    app.buttons["删除搜索记录周杰伦"].tap()
    XCTAssertFalse(app.buttons["history-周杰伦"].exists)
  }
}

extension WelcomeTests {
  func testAutoMixSettings() {
    let app = launch()
    app.buttons["skip"].tap()
    openProfile(app)
    app.buttons["播放与音质"].tap()
    XCTAssertTrue(app.navigationBars["播放与音质"].waitForExistence(timeout: 4))
    let mix = app.buttons["AutoMix"]
    for _ in 0..<3 where !mix.isHittable { app.swipeUp() }
    XCTAssertTrue(mix.isHittable)
    XCTAssertTrue(mix.isSelected, "未设置歌曲衔接时应默认选中 AutoMix")
    XCTAssertTrue(app.sliders["fadeSeconds"].exists)
    XCTAssertTrue(app.staticTexts["最长渐变时间"].exists)
    snapshot("AutoMix", app)
    app.buttons["无缝播放"].tap()
    XCTAssertFalse(app.sliders["fadeSeconds"].exists)
  }

  func testCacheControls() {
    let app = launch()
    app.buttons["skip"].tap()
    openProfile(app)
    app.buttons["storage"].tap()
    XCTAssertTrue(app.buttons["usage-3"].waitForExistence(timeout: 5))
    XCTAssertTrue(app.buttons["usage-4"].exists)
    app.swipeUp()
    let toggle = app.switches["播放时自动缓存"].firstMatch
    XCTAssertTrue(toggle.waitForExistence(timeout: 4))
    let initial = toggle.value as? String
    toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.91, dy: 0.5)).tap()
    XCTAssertNotEqual(toggle.value as? String, initial)
    toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.91, dy: 0.5)).tap()
    XCTAssertEqual(toggle.value as? String, initial)
    XCTAssertTrue(app.switches["缓存逐字歌词与翻译"].firstMatch.exists)
    XCTAssertTrue(app.buttons["清理全部缓存"].exists)
    snapshot("缓存设置", app)
  }

  func testStorage() {
    let app = launch()
    app.buttons["skip"].tap()
    // Browsing 新发现 fills the cover cache.
    app.tabBars.buttons["新发现"].tap()
    let feature = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'feature-'"))
      .firstMatch
    XCTAssertTrue(feature.waitForExistence(timeout: 25))
    openProfile(app)
    app.buttons["storage"].tap()
    XCTAssertTrue(app.buttons["usage-0"].waitForExistence(timeout: 4))
    XCTAssertTrue(app.buttons["usage-1"].exists)
    XCTAssertTrue(app.descendants(matching: .any)["usage-ring"].firstMatch.exists)
    snapshot("缓存", app)
    let clear = app.buttons["clearCovers"]
    if !clear.isHittable { app.swipeUp() }
    if clear.isEnabled {
      clear.tap()
      app.buttons.matching(NSPredicate(format: "label BEGINSWITH '清理 '")).firstMatch.tap()
      XCTAssertTrue(clear.wait(for: \.isEnabled, toEqual: false, timeout: 4))
    }
  }
}

extension WelcomeTests {
  private func snapshot(_ name: String, _ app: XCUIApplication) {
    let shot = XCTAttachment(screenshot: app.screenshot())
    shot.name = name
    shot.lifetime = .keepAlways
    add(shot)
  }
}

extension WelcomeTests {
  func testCloudUI() {
    let app = launch()
    snapshot("启动入口", app)
    app.buttons["skip"].tap()
    app.tabBars.buttons["资料库"].tap()
    app.buttons["openCloud"].tap()
    XCTAssertTrue(app.webViews.buttons["手机号登录"].waitForExistence(timeout: 30))
    snapshot("网页登录", app)
    XCTAssertTrue(app.staticTexts["等待扫码"].exists == false)
    app.navigationBars.buttons["扫码登录"].tap()
    XCTAssertTrue(app.staticTexts["等待扫码"].waitForExistence(timeout: 35))
    app.buttons["closeLogin"].tap()
    XCTAssertTrue(app.buttons["openCloud"].waitForExistence(timeout: 5))
  }
}

extension WelcomeTests {
  func testCloudPlay() {
    let app = launch()
    app.buttons["skip"].tap()
    app.tabBars.buttons.element(boundBy: 4).tap()
    let field = app.textFields["searchInput"]
    XCTAssertTrue(field.waitForExistence(timeout: 5))
    field.tap()
    field.typeText("Pianoboy\n")
    app.buttons["scope-歌曲"].tap()
    let row = app.buttons["song--139774"]
    XCTAssertTrue(row.waitForExistence(timeout: 25))
    row.tap()
    XCTAssertTrue(app.buttons["miniPlayer"].waitForExistence(timeout: 8))
    app.buttons["miniPlayer"].tap()
    // The shared full-screen player shows the online song.
    XCTAssertTrue(app.staticTexts["playerTitle"].waitForExistence(timeout: 8))
    XCTAssertFalse(app.staticTexts["playerTitle"].label.isEmpty)
    let elapsed = app.staticTexts["elapsedTime"]
    let advancing = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "label != '0:00' AND label != ''"), object: elapsed)
    XCTAssertEqual(XCTWaiter.wait(for: [advancing], timeout: 35), .completed)
    app.buttons["暂停"].firstMatch.tap()
    XCTAssertTrue(app.buttons["播放"].firstMatch.waitForExistence(timeout: 4))
    let held = elapsed.label
    sleep(2)
    XCTAssertEqual(elapsed.label, held)
    snapshot("在线播放", app)
    app.buttons["评论"].firstMatch.tap()
    XCTAssertTrue(app.descendants(matching: .any)["comment"].firstMatch.waitForExistence(timeout: 25))
    snapshot("评论", app)
  }
}

extension WelcomeTests {
  func testAllLibrarySongs() {
    let app = launch()
    app.buttons["skip"].tap()
    app.tabBars.buttons["资料库"].tap()
    let all = app.buttons["library-allSongs"]
    XCTAssertTrue(all.waitForExistence(timeout: 5))
    all.tap()
    XCTAssertTrue(app.navigationBars["全部歌曲"].waitForExistence(timeout: 5))
    XCTAssertTrue(app.staticTexts["暂无歌曲"].waitForExistence(timeout: 5))
    snapshot("全部歌曲", app)
    app.navigationBars.buttons.firstMatch.tap()
    app.buttons["editLibrary"].tap()
    XCTAssertTrue(app.staticTexts["显示的分类"].waitForExistence(timeout: 4))
    app.buttons["完成"].tap()
    XCTAssertTrue(all.waitForExistence(timeout: 4))
  }
}

extension WelcomeTests {
  func testCommentReplies() {
    let app = launch()
    app.buttons["skip"].tap()
    app.tabBars.buttons.element(boundBy: 4).tap()
    let field = app.textFields["searchInput"]
    XCTAssertTrue(field.waitForExistence(timeout: 5))
    field.tap()
    field.typeText("Pianoboy\n")
    app.buttons["scope-歌曲"].tap()
    let song = app.buttons["song--139774"]
    XCTAssertTrue(song.waitForExistence(timeout: 25))
    song.press(forDuration: 1)
    app.buttons["查看评论"].firstMatch.tap()
    let replies = app.buttons["openReplies"].firstMatch
    XCTAssertTrue(replies.waitForExistence(timeout: 16))
    replies.tap()
    XCTAssertTrue(app.staticTexts["floorTotal"].waitForExistence(timeout: 5))
    XCTAssertTrue(app.descendants(matching: .any)["commentLikes"].firstMatch.waitForExistence(timeout: 12))
    snapshot("楼中楼", app)
    app.navigationBars["回复"].buttons.firstMatch.tap()
    XCTAssertTrue(replies.waitForExistence(timeout: 5))
    app.segmentedControls.buttons["最新"].tap()
    XCTAssertTrue(app.descendants(matching: .any)["commentLikes"].firstMatch.waitForExistence(timeout: 12))
  }
}

extension WelcomeTests {
  func testAlbumCredits() {
    let app = launch()
    app.buttons["skip"].tap()
    app.tabBars.buttons.element(boundBy: 4).tap()
    let field = app.textFields["searchInput"]
    XCTAssertTrue(field.waitForExistence(timeout: 5))
    field.tap()
    field.typeText("认了吧\n")
    app.buttons["scope-专辑"].tap()
    let album = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'cloudAlbum-'")).firstMatch
    XCTAssertTrue(album.waitForExistence(timeout: 20))
    album.tap()
    let credits = app.buttons["albumCredits"]
    XCTAssertTrue(credits.waitForExistence(timeout: 20))
    snapshot("专辑详情", app)
    credits.tap()
    XCTAssertTrue(app.navigationBars["制作人员"].waitForExistence(timeout: 5))
    let track = app.buttons["creditTrack"].firstMatch
    XCTAssertTrue(track.waitForExistence(timeout: 5))
    track.tap()
    let second = app.buttons.matching(NSPredicate(format: "label BEGINSWITH '2 ·'")).firstMatch
    XCTAssertTrue(second.waitForExistence(timeout: 4))
    let name = second.label
    second.tap()
    XCTAssertTrue(track.waitForExistence(timeout: 4))
    XCTAssertTrue(track.label.contains(name) || (track.value as? String)?.contains(name) == true)
    _ = app.staticTexts["制作信息"].waitForExistence(timeout: 4)
    snapshot("专辑署名", app)
    app.buttons["完成"].firstMatch.tap()
    XCTAssertTrue(credits.waitForExistence(timeout: 5))
  }
}

extension WelcomeTests {
  func testQueueBatch() {
    let app = launch()
    app.buttons["skip"].tap()
    app.tabBars.buttons.element(boundBy: 4).tap()
    let field = app.textFields["searchInput"]
    XCTAssertTrue(field.waitForExistence(timeout: 5))
    field.tap()
    field.typeText("Pianoboy\n")
    app.buttons["scope-歌曲"].tap()
    let play = app.buttons["playAll"].firstMatch
    XCTAssertTrue(play.waitForExistence(timeout: 20))
    play.tap()
    app.tabBars.buttons["资料库"].tap()
    let queue = app.buttons["library-queue"]
    XCTAssertTrue(queue.waitForExistence(timeout: 5))
    queue.tap()
    app.buttons["queueMenu"].tap()
    app.buttons["选择与排序"].tap()
    let rows = app.cells
    XCTAssertTrue(rows.element(boundBy: 4).waitForExistence(timeout: 5))
    rows.element(boundBy: 4).tap()
    rows.element(boundBy: 3).tap()
    XCTAssertTrue(app.buttons["queueBatch"].isEnabled)
    snapshot("队列多选", app)
    app.buttons["queueBatch"].tap()
    XCTAssertTrue(app.buttons["queueMoveToEnd"].isEnabled)
    app.buttons["queueMoveToEnd"].tap()
    let undo = app.buttons["undoQueueEdit"]
    XCTAssertTrue(undo.waitForExistence(timeout: 5))
    undo.tap()
    XCTAssertFalse(undo.exists)
  }
}

extension WelcomeTests {
  func testDownloadTabs() {
    let app = launch()
    app.buttons["skip"].tap()
    app.tabBars.buttons["资料库"].tap()
    let button = app.buttons["library-downloads"]
    guard button.waitForExistence(timeout: 5) else { return XCTFail("找不到下载入口") }
    button.tap()
    let jobs = app.segmentedControls.buttons.matching(NSPredicate(format: "label BEGINSWITH '任务'")).firstMatch
    guard jobs.waitForExistence(timeout: 5) else { return XCTFail("找不到下载任务") }
    jobs.tap()
    XCTAssertTrue(app.staticTexts["没有下载任务"].waitForExistence(timeout: 4))
    XCTAssertTrue(app.switches["仅在 Wi-Fi 下下载"].firstMatch.exists)
  }
}

extension WelcomeTests {
  func testArtistHeaderScroll() {
    continueAfterFailure = false
    for (term, name, theme) in [("涅槃", "Nirvana", "1"), ("陈奕迅", "陈奕迅", "2"), ("林肯公园", "Linkin Park", "1")] {
      let app = XCUIApplication()
      app.launchEnvironment["MUSIC_TEST_SUITE"] = "MusicUITest." + UUID().uuidString
      app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
                             "-previewTab", "4", "-previewSearch", term, "-theme", theme]
      app.launch()
      app.buttons["skip"].tap()
      let artist = app.buttons["artist-" + name]
      XCTAssertTrue(artist.waitForExistence(timeout: 25))
      artist.tap()
      let hot = app.buttons["artistTab-热门"]
      XCTAssertTrue(hot.waitForExistence(timeout: 20))
      XCTAssertTrue(app.buttons["playAll"].waitForExistence(timeout: 15))
      let initialY = hot.frame.minY
      snapshot(name + "-top", app)
      let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.51, dy: 0.76))
      let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.51, dy: 0.62))
      start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.35)
      XCTAssertLessThan(hot.frame.minY, initialY - 50)
      snapshot(name + "-scroll", app)
      XCTAssertFalse(app.navigationBars.staticTexts[name].exists)
      XCTAssertTrue(hot.isHittable)
      app.buttons["artistTab-全部歌曲"].tap()
      XCTAssertTrue(app.buttons["最热"].waitForExistence(timeout: 5))
      hot.tap()
      XCTAssertTrue(app.buttons["playAll"].waitForExistence(timeout: 10))
      app.swipeUp()
      XCTAssertTrue(app.navigationBars.staticTexts[name].waitForExistence(timeout: 4))
      app.terminate()
    }
  }
}

extension WelcomeTests {
  func testQQEntryAndMethodSwitch() {
    let app = launch()
    let entry = app.buttons["openQQ"]
    XCTAssertTrue(entry.waitForExistence(timeout: 6))
    entry.tap()
    app.buttons["qqScan"].tap()
    XCTAssertTrue(app.images["qqCode"].waitForExistence(timeout: 25))
    app.buttons["qqBack"].tap()
    XCTAssertTrue(app.staticTexts["wechatScreenHint"].exists)
    app.buttons["wechatScan"].tap()
    XCTAssertTrue(app.images["qqCode"].waitForExistence(timeout: 35))
    XCTAssertTrue(app.buttons["wechatTransfer"].waitForExistence(timeout: 4))
    XCUIDevice.shared.press(.home)
    app.activate()
    XCTAssertTrue(app.images["qqCode"].waitForExistence(timeout: 5))
    XCTAssertTrue(app.buttons["wechatTransfer"].exists)
    app.buttons["closeQQ"].tap()
    app.buttons["skip"].tap()
    openProfile(app)
    entry.tap()
    XCTAssertTrue(app.buttons["wechatScan"].waitForExistence(timeout: 5))
    XCTAssertTrue(app.buttons["qqScan"].exists)
    app.buttons["closeQQ"].tap()
    XCTAssertTrue(app.buttons["openCloud"].waitForExistence(timeout: 5))
  }
}

extension WelcomeTests {
  func testQQSearchEntry() {
    let app = launch()
    app.buttons["skip"].tap()
    app.tabBars.buttons.element(boundBy: 4).tap()
    let field = app.textFields["searchInput"]
    field.tap()
    field.typeText("七里香")
    XCTAssertTrue(app.buttons["scope-歌曲"].waitForExistence(timeout:5))
    XCTAssertFalse(app.buttons["scope-QQ 音乐"].exists)
    XCTAssertTrue(app.buttons["songSourcePicker"].waitForExistence(timeout:35))
    XCTAssertFalse(app.buttons["openQQ"].exists)
    snapshot("统一搜索",app)
  }
}

extension WelcomeTests {
  func testQQLibraryGuest() {
    let app = launch()
    app.buttons["skip"].tap()
    app.tabBars.buttons["资料库"].tap()
    XCTAssertTrue(app.buttons["connectMusic"].waitForExistence(timeout:5))
    XCTAssertFalse(app.buttons["qqLibrary"].exists)
    XCTAssertFalse(app.buttons["openQQ"].exists)
    snapshot("游客资料库",app)
    app.buttons["connectMusic"].tap()
    let entry = app.buttons["openQQ"]
    XCTAssertTrue(entry.waitForExistence(timeout:5))
    entry.tap()
    XCTAssertTrue(app.buttons["qqPhone"].waitForExistence(timeout:5))
    XCTAssertTrue(app.buttons["wechatScan"].waitForExistence(timeout:5))
    XCTAssertTrue(app.buttons["qqScan"].exists)
    app.buttons["closeQQ"].tap()
  }
}

extension WelcomeTests {
  func testUnifiedSearchSources() {
    let app = launch()
    app.buttons["skip"].tap()
    app.tabBars.buttons.element(boundBy:4).tap()
    let field = app.textFields["searchInput"]
    field.tap()
    field.typeText("十年\n")
    let menu = app.buttons.matching(identifier:"searchSources").firstMatch
    XCTAssertTrue(menu.waitForExistence(timeout:40))
    menu.tap()
    let qq = app.buttons.matching(NSPredicate(format:"label CONTAINS '需登录'")).firstMatch
    XCTAssertTrue(qq.waitForExistence(timeout:5))
    XCTAssertFalse(qq.isEnabled)
    XCTAssertTrue(app.buttons["自动选择"].exists)
    XCTAssertTrue(app.buttons.matching(NSPredicate(format:"label BEGINSWITH '网易云音乐'")).firstMatch.exists)
  }
}

extension WelcomeTests {
  func testUnifiedGuestSongLogin() {
    let app = launch()
    app.buttons["skip"].tap()
    app.tabBars.buttons.element(boundBy:4).tap()
    let field = app.textFields["searchInput"]
    field.tap()
    field.typeText("七里香\n")
    let picker = app.buttons["songSourcePicker"]
    guard picker.waitForExistence(timeout:40) else { return XCTFail("未加载双平台结果") }
    XCTAssertFalse(app.buttons["openQQ"].exists)
    picker.tap()
    app.buttons["QQ 音乐"].firstMatch.tap()
    XCTAssertTrue(picker.wait(for: \.label, toEqual: "QQ 音乐", timeout: 4))
    let original = app.buttons.matching(NSPredicate(format:"identifier BEGINSWITH 'song-' AND label CONTAINS '周杰伦'")).firstMatch
    XCTAssertTrue(original.waitForExistence(timeout:40))
    original.tap()
    XCTAssertTrue(app.buttons["wechatScan"].waitForExistence(timeout:6))
    app.buttons["closeQQ"].tap()
  }
}

extension WelcomeTests {
  func testQQPhoneEntryWithoutSMS() {
    let app = launch()
    XCTAssertTrue(app.buttons["openQQ"].waitForExistence(timeout:6))
    app.buttons["openQQ"].tap()
    app.buttons["qqPhone"].tap()
    let send = app.buttons["qqSendSMS"]
    XCTAssertTrue(send.waitForExistence(timeout:4))
    XCTAssertFalse(send.isEnabled)
    XCTAssertTrue(app.textFields["短信验证码"].exists)
    app.buttons["更换登录方式"].tap()
    XCTAssertTrue(app.buttons["wechatScan"].waitForExistence(timeout:4))
  }
}

extension WelcomeTests {
  func testSongCategoryHasBothSources() {
    let app = launch()
    app.buttons["skip"].tap()
    app.tabBars.buttons.element(boundBy:4).tap()
    let field = app.textFields["searchInput"]
    field.tap()
    field.typeText("十年\n")
    let songs = app.buttons["scope-歌曲"]
    XCTAssertTrue(songs.waitForExistence(timeout:6))
    songs.tap()
    let picker = app.buttons["songSourcePicker"]
    XCTAssertTrue(picker.waitForExistence(timeout:40))
    XCTAssertFalse(app.buttons["openQQ"].exists)
    picker.tap()
    app.buttons["QQ 音乐"].firstMatch.tap()
    XCTAssertTrue(picker.wait(for: \.label, toEqual: "QQ 音乐", timeout: 4))
    picker.tap()
    app.buttons["网易云"].firstMatch.tap()
    XCTAssertTrue(picker.wait(for: \.label, toEqual: "网易云音乐", timeout: 4))
  }
}

extension WelcomeTests {
  func testQQAlbumToArtistAndReleases() {
    let app = launch()
    app.buttons["skip"].tap()
    app.tabBars.buttons.element(boundBy:4).tap()
    let field = app.textFields["searchInput"]
    field.tap()
    field.typeText("若你碰到他\n")
    let scope = app.buttons["scope-专辑"]
    XCTAssertTrue(scope.waitForExistence(timeout:5))
    scope.tap()
    let album = app.buttons["qqItem-若你碰到他"].firstMatch
    XCTAssertTrue(album.waitForExistence(timeout:30))
    album.tap()
    let singer = app.buttons["qqAlbumArtist"].firstMatch
    XCTAssertTrue(singer.waitForExistence(timeout:30))
    XCTAssertTrue(app.staticTexts.matching(NSPredicate(format:"label CONTAINS '共 10 首'")).firstMatch.waitForExistence(timeout:20))
    XCTAssertFalse(app.staticTexts["NEW"].exists)
    XCTAssertFalse(app.buttons["openQQ"].exists)
    snapshot("QQAlbum",app)
    singer.tap()
    let tabs = app.segmentedControls["qqArtistTabs"]
    XCTAssertTrue(tabs.waitForExistence(timeout:6))
    XCTAssertFalse(app.buttons["openQQ"].exists)
    XCTAssertTrue(app.buttons["followArtist"].waitForExistence(timeout:8))
    snapshot("QQArtist",app)
    tabs.buttons["最新"].tap()
    tabs.buttons["专辑"].tap()
    let first = app.buttons.matching(NSPredicate(format:"identifier BEGINSWITH 'qqItem-'")).firstMatch
    XCTAssertTrue(first.waitForExistence(timeout:25))
    _ = app.images.matching(identifier:"loadedCover").element(boundBy:2).waitForExistence(timeout:6)
    snapshot("QQReleases",app)
    first.tap()
    XCTAssertTrue(app.navigationBars["专辑"].waitForExistence(timeout:6))
  }
}

extension WelcomeTests {
  func testQQPlaylistGuestDiscussion() {
    let app = launch()
    app.buttons["skip"].tap()
    app.tabBars.buttons["新发现"].tap()
    let first = app.buttons.matching(NSPredicate(format:"identifier BEGINSWITH 'qqItem-'")).firstMatch
    guard first.waitForExistence(timeout:30) else { return XCTFail("未显示推荐歌单") }
    first.tap()
    let comments = app.buttons["qqPlaylistComments"]
    guard comments.waitForExistence(timeout:10) else { return XCTFail("未找到歌单评论") }
    _ = app.images["loadedCover"].firstMatch.waitForExistence(timeout:10)
    XCTAssertFalse(app.buttons["openQQ"].exists)
    snapshot("QQPlaylist",app)
    comments.tap()
    XCTAssertTrue(app.navigationBars["歌单评论"].waitForExistence(timeout:5))
    let write = app.buttons["写评论"]
    XCTAssertTrue(write.waitForExistence(timeout:5))
    XCTAssertTrue(app.buttons["最新"].firstMatch.isSelected)
    snapshot("QQDiscussion",app)
    write.tap()
    XCTAssertTrue(app.buttons["qqPhone"].waitForExistence(timeout:5))
  }
}

extension WelcomeTests {
  func testFavoriteLibrarySearchAsGuest() {
    let app = launch()
    app.buttons["skip"].tap()
    app.tabBars.buttons["资料库"].tap()
    let favorites = app.buttons["library-0"]
    XCTAssertTrue(favorites.waitForExistence(timeout:5))
    favorites.tap()
    XCTAssertTrue(app.staticTexts["还没有喜欢的歌曲"].waitForExistence(timeout:5))
    let field = app.searchFields.firstMatch
    if !field.waitForExistence(timeout:2) || !field.isHittable { app.swipeDown() }
    XCTAssertTrue(field.waitForExistence(timeout:5))
    field.tap()
    field.typeText("Beyond")
    XCTAssertTrue(app.staticTexts["还没有喜欢的歌曲"].waitForNonExistence(timeout:5))
    snapshot("收藏搜索",app)
  }
}

extension WelcomeTests {
  func testMergedNanQuanArtist() {
    let app = launch()
    app.buttons["skip"].tap()
    app.tabBars.buttons.element(boundBy:4).tap()
    let field = app.textFields["searchInput"]
    field.tap()
    field.typeText("南拳妈妈\n")
    let artist = app.buttons["artist-南拳妈妈"]
    guard artist.waitForExistence(timeout:35) else { snapshot("歌手搜索失败",app); return XCTFail("未找到南拳妈妈") }
    artist.tap()
    let filter = app.buttons["artistSources"].firstMatch
    guard filter.waitForExistence(timeout:40) else { snapshot("歌手页未合并",app); return XCTFail("歌手页未合并") }
    let rain = app.buttons.matching(NSPredicate(format:"identifier BEGINSWITH 'song-' AND label CONTAINS '下雨天'")).firstMatch
    XCTAssertTrue(rain.waitForExistence(timeout:10))
    XCTAssertFalse(rain.label.contains("不可播"))
    let follow = app.buttons["followArtist"]
    XCTAssertTrue(follow.isHittable)
    follow.tap()
    XCTAssertTrue(app.buttons["登录 QQ 音乐"].waitForExistence(timeout:5))
    XCTAssertTrue(app.buttons["登录网易云音乐"].exists)
    if app.buttons["取消"].firstMatch.exists { app.buttons["取消"].firstMatch.tap() }
    else { app.coordinate(withNormalizedOffset:CGVector(dx:0.1,dy:0.2)).tap() }
    XCTAssertTrue(app.buttons["登录 QQ 音乐"].waitForNonExistence(timeout:5))
    snapshot("南拳妈妈热门",app)
    app.buttons["artistTab-全部歌曲"].tap()
    XCTAssertTrue(app.segmentedControls.buttons["最新"].waitForExistence(timeout:6))
    XCTAssertTrue(rain.waitForExistence(timeout:25))
    XCTAssertFalse(rain.label.contains("不可播"))
    rain.tap()
    XCTAssertTrue(app.buttons["qqPhone"].waitForExistence(timeout:8))
  }
}

extension WelcomeTests {
  func testSongInfoAndFollowEntry() {
    let app = launch()
    app.buttons["skip"].tap()
    app.tabBars.buttons.element(boundBy:4).tap()
    let field = app.textFields["searchInput"]
    field.tap()
    field.typeText("十年\n")
    let menu = app.buttons.matching(identifier:"searchSources").firstMatch
    XCTAssertTrue(menu.waitForExistence(timeout:35))
    let track = app.buttons.matching(NSPredicate(format:"identifier BEGINSWITH 'song-' AND label CONTAINS '十年'")).firstMatch
    XCTAssertTrue(track.waitForExistence(timeout:10))
    track.press(forDuration:0.8)
    let info = app.buttons["歌曲信息"].firstMatch
    XCTAssertTrue(info.waitForExistence(timeout:5))
    info.tap()
    XCTAssertTrue(app.navigationBars["歌曲信息"].waitForExistence(timeout:6))
    let artist = app.buttons.matching(NSPredicate(format:"label CONTAINS '艺人' AND label CONTAINS '陈奕迅'")).firstMatch
    XCTAssertTrue(artist.waitForExistence(timeout:10))
    snapshot("歌曲信息",app)
    artist.tap()
    XCTAssertTrue(app.buttons["followArtist"].waitForExistence(timeout:8))
  }
}

extension WelcomeTests {
  func testCloudQRBlockedRecovery() {
    let app = XCUIApplication()
    app.launchEnvironment["MUSIC_TEST_SUITE"] = "MusicUITest." + UUID().uuidString
    app.launchEnvironment["TEST_QR_BLOCKED"] = "1"
    app.launchArguments = ["-AppleLanguages","(zh-Hans)","-AppleLocale","zh_CN"]
    app.launch()
    app.buttons["openCloud"].tap()
    let qr = app.navigationBars.buttons["扫码登录"]
    XCTAssertTrue(qr.waitForExistence(timeout:8))
    qr.tap()
    let web = app.buttons["cloudUseWeb"]
    XCTAssertTrue(web.waitForExistence(timeout:6))
    XCTAssertTrue(app.staticTexts.matching(NSPredicate(format:"label CONTAINS '8821'")).firstMatch.exists)
    XCTAssertFalse(app.buttons["刷新二维码"].exists)
    web.tap()
    XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout:8))
  }
}
