import SwiftUI

struct NativeHomeBriefView: View {
    let model: NativeHomeBrief
    var backTitle = "Back"
    var onSignIn: () -> Void = {}
    let onBack: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var localTimeZone
    @Environment(\.scenePhase) private var scenePhase
    @State private var detail: Detail?

    var body: some View {
        let readerTask = ReaderTaskID(revision: model.readerRevision, active: scenePhase == .active)
        GeometryReader { geometry in
            let width = max(0, min(geometry.size.width, 1_000) - 2 * Spectrum.Space.xxl)
            ScrollViewReader { proxy in
                ScrollView {
                    if model.isFirstStart && !model.isCustomizing {
                        firstStart
                            .frame(maxWidth: min(width, 616))
                    } else {
                        reader(width: width)
                            .frame(width: width, alignment: .leading)
                    }
                }
                .onChange(of: model.confirmation) { _, confirmation in
                    guard confirmation != nil else { return }
                    Task { @MainActor in
                        await Task.yield()
                        proxy.scrollTo("homeBrief.customize.review", anchor: .bottom)
                    }
                }
                .onChange(of: model.isEditingLocation) { _, editing in
                    guard editing else { return }
                    Task { @MainActor in
                        await Task.yield()
                        proxy.scrollTo("homeBrief.customize.location", anchor: .bottom)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Spectrum.canvas)
        .foregroundStyle(Spectrum.text)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("homeBrief.reader")
        .task(id: readerTask) {
            guard readerTask.active else { return }
            model.expireResults()
            await model.runReaderForeground()
        }
        .sheet(item: $detail) { detail in
            detailSheet(detail)
        }
    }

    private struct ReaderTaskID: Equatable {
        let revision: UUID
        let active: Bool
    }

    private var firstStart: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.xl) {
            backButton
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.bottom, -Spectrum.Space.md)

            welcomePanel(
                "Home",
                message: model.isRemote ? "Weather is off until you set it up." : "All cards are off until you choose them.",
                isIntroduction: true
            ) {
                chooseCardsButton
            }

            if model.isRemote { goodNews }
            privacy
        }
        .padding(.top, Spectrum.Space.md)
        .padding(.bottom, Spectrum.Space.xxl)
    }

    private func reader(width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.xl) {
            header
            if model.isChecking && model.scenario != .checking { checkingProgress }
            if model.isCustomizing {
                NativeHomeBriefCustomize(model: model)
            } else {
                VStack(alignment: .leading, spacing: Spectrum.Space.lg) {
                    if model.scenario == .cached, !model.isNoticeDismissed, !model.isChecking {
                        offlineNotice
                    }
                    readerContent(width: width)
                }
            }
            privacy
        }
        .padding(.vertical, Spectrum.Space.xxl)
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: Spectrum.Space.lg) {
                headerTitle.fixedSize()
                Spacer(minLength: 0)
                headerActions.fixedSize()
            }
            VStack(alignment: .leading, spacing: Spectrum.Space.md) {
                headerTitle
                headerActions
            }
        }
    }

    private var headerTitle: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
            HStack(spacing: Spectrum.Space.sm) {
                RavenMark(size: 24)
                Text("Home")
                    .font(font(Spectrum.TypeSize.largeHeading, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: Spectrum.Space.md) {
                    headerDate
                    savedUpdatesLabel
                }
                VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
                    headerDate
                    savedUpdatesLabel
                }
            }
        }
    }

    private var headerDate: some View {
        Text(displayDate.formatted(.dateTime.weekday(.wide).month(.wide).day().locale(locale)))
            .font(font(Spectrum.TypeSize.control))
            .foregroundStyle(Spectrum.secondary)
    }

    private var displayDate: Date {
#if DEBUG && !FUSION_RELEASE_BUILD
        return model.isPreview ? sampleDate : model.readerDate
#else
        return model.readerDate
#endif
    }

    @ViewBuilder
    private var savedUpdatesLabel: some View {
        if model.scenario == .cached {
            Text("Saved updates")
                .font(font(Spectrum.TypeSize.small, weight: .medium))
                .foregroundStyle(Spectrum.warning)
        }
    }

    private var headerActions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Spectrum.Space.sm) {
                backButton
                customizeButton
            }
            VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
                backButton
                customizeButton
            }
        }
    }

    private var backButton: some View {
        Button {
            if !model.goBackWithinHome() { onBack() }
        } label: {
            Label(currentBackTitle, systemImage: "chevron.left")
                .font(font(Spectrum.TypeSize.control, weight: .medium))
                .frame(minHeight: 24)
        }
        .buttonStyle(.bordered)
        .disabled(model.isSaving)
        .accessibilityIdentifier("homeBrief.back")
    }

    private var currentBackTitle: String {
        if model.confirmation != nil || model.isEditingLocation { return "Back to Customize" }
        return model.isCustomizing ? "Back to Home" : backTitle
    }

    @ViewBuilder
    private var customizeButton: some View {
        if !model.isCustomizing && showsCustomize {
            Button(action: model.openCustomize) {
                Label("Customize", systemImage: "slider.horizontal.3")
                    .font(font(Spectrum.TypeSize.control, weight: .medium))
                    .frame(minHeight: 24)
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("homeBrief.customize")
        }
    }

    private var showsCustomize: Bool {
        switch model.scenario {
        case .checking, .checkFailed, .noServer, .unavailable, .signIn, .offlineEmpty: false
        default: true
        }
    }

    private var chooseCardsButton: some View {
        Button("Choose cards", action: model.openCustomize)
            .font(font(Spectrum.TypeSize.control, weight: .medium))
            .buttonStyle(HomeBriefPrimaryButtonStyle())
            .accessibilityIdentifier("homeBrief.chooseCards")
    }

    private var checkingProgress: some View {
        HStack(spacing: Spectrum.Space.md) {
            ProgressView().controlSize(.small).accessibilityHidden(true)
            Text("Checking for updates…")
                .font(font(Spectrum.TypeSize.body))
                .foregroundStyle(Spectrum.secondary)
        }
    }

    @ViewBuilder
    private func readerContent(width: CGFloat) -> some View {
        switch model.scenario {
        case .checking:
            checkingProgress
        case .noServer:
            welcomePanel("Connect a Fusion server",
                         message: "Daily Brief reads updates from your Fusion server.") { EmptyView() }
                .frame(maxWidth: 600)
        case .unavailable:
            welcomePanel("Daily Brief isn’t available on this server yet.") { EmptyView() }
                .frame(maxWidth: 600)
                .accessibilityIdentifier("homeBrief.unavailable")
        case .checkFailed:
            welcomePanel("Couldn’t check for updates",
                         message: model.readFailure ?? "Couldn’t verify your server connection.") {
                if model.canRetryRead { retryButton }
            }
                .frame(maxWidth: 600)
        case .signIn:
            welcomePanel("Sign in to Raven",
                         message: model.readFailure ?? "Open Account settings to continue with your account.") {
                Button("Sign in to Raven", action: onSignIn)
                    .font(font(Spectrum.TypeSize.control, weight: .medium))
                    .buttonStyle(HomeBriefPrimaryButtonStyle())
                    .accessibilityIdentifier("homeBrief.signIn")
            }
            .frame(maxWidth: 600)
        case .offlineEmpty:
            welcomePanel("No connection", message: "No saved updates to show.") {
                if model.canRetryRead { retryButton }
            }
                .frame(maxWidth: 600)
                .accessibilityIdentifier("homeBrief.offline")
        default:
            if model.isHomeOff {
                welcomePanel(
                    "Home is off",
                    message: "Home won’t update anything. You can turn it back on when you’re ready."
                ) { chooseCardsButton }
                .frame(maxWidth: 600)
            } else if model.enabledCards.isEmpty {
                welcomePanel(
                    "All cards are off",
                    message: allCardsOffMessage
                ) { chooseCardsButton }
                .frame(maxWidth: 600)
                if model.isRemote {
                    goodNews
                    if model.weatherSample != nil { weather }
                }
            } else {
                cards(width: width)
            }
        }
    }

    private var allCardsOffMessage: String {
        if model.usesLiveWeather { return "Turn on Weather to see updates from your Node." }
        return model.isRemote ? "Choose when your Node checks the weather." : "Turn on the cards you want Raven to update."
    }

    private func welcomePanel<Action: View>(
        _ title: String,
        message: String? = nil,
        isIntroduction: Bool = false,
        @ViewBuilder action: () -> Action
    ) -> some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.md) {
            RavenMark(size: 36)
                .frame(width: 52, height: 52)
                .background(Spectrum.raised, in: RoundedRectangle(cornerRadius: Spectrum.Radius.lg))
            VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
                Text(title)
                    .font(font(isIntroduction ? Spectrum.TypeSize.largeHeading : Spectrum.TypeSize.heading, weight: .semibold))
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                if let message {
                    Text(message)
                        .font(font(Spectrum.TypeSize.body))
                        .foregroundStyle(Spectrum.secondary)
                        .lineSpacing(3)
                }
            }
            action()
                .padding(.top, Spectrum.Space.xs)
        }
        .padding(Spectrum.Space.xl)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Spectrum.field, in: RoundedRectangle(cornerRadius: Spectrum.Radius.xxl))
        .overlay {
            RoundedRectangle(cornerRadius: Spectrum.Radius.xxl)
                .strokeBorder(Spectrum.separator)
                .allowsHitTesting(false)
        }
    }

    private var offlineNotice: some View {
        NativeDismissibleNoticeStrip(identity: "homeBrief.cached", onDismiss: model.dismissNotice) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: Spectrum.Space.md) {
                    offlineMessage.fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 0)
                    if model.canRetryRead { retryButton }
                }
                VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
                    offlineMessage
                    if model.canRetryRead { retryButton }
                }
            }
        }
        .padding(Spectrum.Space.md)
        .background(Spectrum.field, in: RoundedRectangle(cornerRadius: Spectrum.Radius.md))
        .overlay {
            RoundedRectangle(cornerRadius: Spectrum.Radius.md)
                .strokeBorder(Spectrum.separator)
                .allowsHitTesting(false)
        }
        .accessibilityIdentifier("homeBrief.offlineNotice")
    }

    private var offlineMessage: some View {
        HStack(alignment: .center, spacing: Spectrum.Space.sm) {
            Image(systemName: "wifi.slash")
                .font(font(Spectrum.Metric.actionIcon))
                .foregroundStyle(Spectrum.warning)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
                Text("Showing saved updates")
                    .font(font(Spectrum.TypeSize.body, weight: .semibold))
                Text(model.readFailure ?? "New updates haven’t been checked yet.")
                    .font(font(Spectrum.TypeSize.small))
                    .foregroundStyle(Spectrum.secondary)
            }
        }
    }

    private var retryButton: some View {
        Button("Try again", action: model.retry)
            .font(font(Spectrum.TypeSize.control, weight: .medium))
            .controlSize(.large)
            .buttonStyle(.bordered)
            .accessibilityIdentifier("homeBrief.retry")
    }

    private func cards(width: CGFloat) -> some View {
        let displayedCards: [HomeBriefCard] = model.isRemote ? [.goodNews, .weather] : model.enabledCards
        let fitsSideBySide = displayedCards.count == 2 && width >= 680 * typeScale
        return VStack(alignment: .leading, spacing: Spectrum.Space.lg) {
            HStack(spacing: Spectrum.Space.sm) {
                Text("Raven’s morning brief")
                    .font(font(Spectrum.TypeSize.body, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
            }
            if fitsSideBySide {
                let available = width - Spectrum.Space.xl
                let weatherWidth = available / 2.75
                HStack(alignment: .top, spacing: Spectrum.Space.xl) {
                    goodNews.frame(width: available - weatherWidth, alignment: .leading)
                    weather.frame(width: weatherWidth, alignment: .leading)
                }
            } else {
                VStack(alignment: .leading, spacing: Spectrum.Space.lg) {
                    ForEach(displayedCards) { card in
                        switch card {
                        case .goodNews: goodNews
                        case .weather: weather
                        }
                    }
                }
            }
        }
        .frame(maxWidth: fitsSideBySide ? width : Spectrum.Metric.threadWidth, alignment: .leading)
    }

    private var goodNews: some View {
        let stories = stories
        return VStack(alignment: .leading, spacing: 0) {
            cardHeading(.goodNews)
                .padding(.bottom, Spectrum.Space.md)
            if model.isRemote {
                rule(Spectrum.separator)
                stateText(CardState("Paused", HomeBriefPausedNews.message))
                    .padding(.vertical, Spectrum.Space.md)
            } else if let state = cardState(.goodNews) {
                rule(Spectrum.separator)
                stateText(state)
                    .padding(.vertical, Spectrum.Space.md)
            } else {
                ForEach(stories.indices, id: \.self) { index in
                    rule(Spectrum.separator)
                    storyRow(stories[index], index: index)
                        .padding(.vertical, Spectrum.Space.md)
                }
            }
            if !model.isRemote {
                rule(Spectrum.subtleSeparator)
                cardFooter(.goodNews)
                    .padding(.top, Spectrum.Space.sm)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("homeBrief.card.goodNews")
    }

    private func storyRow(_ story: Story, index: Int) -> some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
            if let region = story.region {
                Text(verbatim: region)
                    .font(font(Spectrum.TypeSize.small))
                    .foregroundStyle(Spectrum.subtleText)
            }
            Text(verbatim: story.title)
                .font(font(16, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            Text(storyCredit(story))
                .font(font(Spectrum.TypeSize.small))
                .foregroundStyle(Spectrum.secondary)
            HStack(spacing: Spectrum.Space.md) {
                detailButton("Read story", id: "homeBrief.story.\(index)", item: .story(index))
                    .accessibilityLabel("Read story: \(story.title)")
                detailButton("CC BY 3.0", id: "homeBrief.license.\(index)", item: .license)
                    .accessibilityLabel("CC BY 3.0 license for \(story.title)")
            }
            .padding(.top, Spectrum.Space.xs)
        }
    }

    private var weather: some View {
        let usesLiveWeather = model.usesLiveWeather
        let sample = model.weatherSample
        return VStack(alignment: .leading, spacing: Spectrum.Space.md) {
            cardHeading(.weather)
            if let notice = model.weatherDeliveryNotice {
                weatherDetail(notice)
                    .accessibilityIdentifier("homeBrief.weather.dailyDelivery")
            }
            if model.isRemote, !model.settings(.weather).isOn, sample != nil {
                Text(usesLiveWeather ? "Saved weather" : "Saved forecast")
                    .font(font(Spectrum.TypeSize.small))
                    .foregroundStyle(Spectrum.secondary)
            }
            if let state = cardState(.weather), !usesLiveWeather || sample == nil {
                if model.isRemote, let place = model.weatherPlaceName { weatherPlaceHeading(place) }
                stateText(state)
            } else if let sample {
                let place = model.weatherPlaceName
                if model.scenario == .staleForecast {
                    Text("Forecast may be out of date")
                        .font(font(Spectrum.TypeSize.small, weight: .semibold))
                        .foregroundStyle(Spectrum.warning)
                }
                VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: Spectrum.Space.md) {
                            temperature(sample.temperature).fixedSize()
                            placeAndConditions(place, conditions: sample.conditions)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
                            temperature(sample.temperature)
                            placeAndConditions(place, conditions: sample.conditions)
                        }
                    }
                    let temperatures = [sample.high.map { "High \($0)" }, sample.low.map { "Low \($0)" }]
                        .compactMap { $0 }
                    if !temperatures.isEmpty {
                        weatherDetail(temperatures.joined(separator: " / "))
                    }
                    if model.showsLiveWeatherReading {
                        liveWeatherDetails(sample)
                    } else {
                        if let valid = sample.validTime {
                            weatherDetail("Forecast valid \(valid.formatted(locale: locale, localTimeZone: localTimeZone))")
                        }
                        if let observed = sample.observedTime {
                            weatherDetail("Forecast issued \(observed.formatted(locale: locale, localTimeZone: localTimeZone))")
                        }
                    }
                }
            } else {
                stateText(CardState("No update yet"))
            }
            VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
                rule(Spectrum.subtleSeparator)
                cardFooter(.weather)
            }
        }
        .padding(Spectrum.Space.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay {
            RoundedRectangle(cornerRadius: Spectrum.Radius.xl)
                .strokeBorder(Spectrum.separator)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("homeBrief.card.weather")
    }

    private func liveWeatherDetails(_ sample: HomeBriefWeatherSample) -> some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
            if sample.isHourlyForecast {
                Text("Hourly forecast")
                    .font(font(Spectrum.TypeSize.small, weight: .medium))
                    .foregroundStyle(Spectrum.secondary)
                    .accessibilityIdentifier("homeBrief.weather.hourlyForecast")
            }
            if let update = sample.updateTime {
                Text("Updated \(update.formatted(locale: locale, localTimeZone: localTimeZone))")
                    .font(font(Spectrum.TypeSize.small))
                    .foregroundStyle(Spectrum.secondary)
                    .accessibilityIdentifier("homeBrief.weather.updated")
            }
            if let age = sample.previousUpdateAge {
                Text("Previous update · \(age) ago")
                    .font(font(Spectrum.TypeSize.small, weight: .semibold))
                    .foregroundStyle(Spectrum.warning)
                    .accessibilityIdentifier("homeBrief.weather.previousUpdate")
            }
            if let forecast = sample.forecastSummary, forecast != sample.conditions {
                weatherDetail("Forecast · \(forecast)")
                    .accessibilityIdentifier("homeBrief.weather.forecastSummary")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func temperature(_ value: String) -> some View {
        Text(value)
            .font(font(Spectrum.TypeSize.largeHeading, weight: .semibold))
    }

    private func weatherDetail(_ text: String) -> some View {
        Text(verbatim: text)
            .font(font(Spectrum.TypeSize.small))
            .foregroundStyle(Spectrum.secondary)
    }

    private func weatherPlaceHeading(_ place: String) -> some View {
        Text(verbatim: place)
            .font(font(Spectrum.TypeSize.body, weight: .semibold))
            .accessibilityIdentifier("homeBrief.weather.place")
    }

    private func placeAndConditions(_ place: String?, conditions: String) -> some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
            if let place { weatherPlaceHeading(place) }
            Text(verbatim: conditions)
                .font(font(Spectrum.TypeSize.small))
                .foregroundStyle(Spectrum.secondary)
        }
    }

    private func cardHeading(_ card: HomeBriefCard) -> some View {
        Label {
            Text(card.title)
                .font(font(Spectrum.TypeSize.heading, weight: .semibold))
        } icon: {
            Image(systemName: card.symbol)
                .font(font(Spectrum.Metric.actionIcon))
                .foregroundStyle(Spectrum.secondary)
                .accessibilityHidden(true)
        }
        .accessibilityAddTraits(.isHeader)
    }

    private func stateText(_ state: CardState) -> some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
            Text(verbatim: state.title)
                .font(font(Spectrum.TypeSize.body, weight: .semibold))
            if let message = state.message {
                Text(verbatim: message)
                    .font(font(Spectrum.TypeSize.body))
                    .foregroundStyle(Spectrum.secondary)
                    .lineSpacing(3)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func cardFooter(_ card: HomeBriefCard) -> some View {
        let usesLiveWeather = card == .weather && model.usesLiveWeather
        return VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
            if model.scenario == .late {
                Text("Scheduled for \(scheduledTime(for: card))")
                    .font(font(Spectrum.TypeSize.small))
                    .foregroundStyle(Spectrum.warning)
            }
            if let attempt = model.settings(card).lastAttempt, !usesLiveWeather || model.weatherSample == nil {
                Text("Last attempt \(attempt.formatted(locale: locale, localTimeZone: localTimeZone))")
                    .font(font(Spectrum.TypeSize.small))
                    .foregroundStyle(Spectrum.subtleText)
                    .accessibilityIdentifier(card == .weather ? "homeBrief.weather.lastAttempt" : "homeBrief.goodNews.lastAttempt")
            }
            if card == .weather {
                if let timing = model.dailyWeatherTiming {
                    weatherDetail("Updates by \(dailyClockTime(timing.deadline))")
                        .accessibilityIdentifier("homeBrief.weather.updateDeadline")
                }
                if model.weatherSample != nil, let waiting = waitingForDailyWeatherMessage {
                    weatherDetail(waiting)
                        .accessibilityIdentifier("homeBrief.weather.waiting")
                }
                if !usesLiveWeather { lastUpdateLabel(card) }
                sourceButton(card)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Spectrum.Space.md) {
                        lastUpdateLabel(card).fixedSize()
                        Spacer(minLength: 0)
                        sourceButton(card).fixedSize()
                    }
                    VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
                        lastUpdateLabel(card)
                        sourceButton(card)
                    }
                }
            }
        }
    }

    private func sourceButton(_ card: HomeBriefCard) -> some View {
        detailButton(
            "Source: \(model.source(card))",
            id: card == .goodNews ? "homeBrief.source.goodNews" : "homeBrief.source.weather",
            item: .source(card)
        )
    }

    private func lastUpdateLabel(_ card: HomeBriefCard) -> some View {
        Text(lastUpdate(for: card))
            .font(font(Spectrum.TypeSize.small))
            .foregroundStyle(Spectrum.subtleText)
    }

    private func detailButton(_ title: String, id: String, item: Detail) -> some View {
        Button {
            detail = item
        } label: {
            Text(title)
                .underline()
                .font(font(Spectrum.TypeSize.small))
                .foregroundStyle(NativeAccentStore.shared.color == .standard ? Spectrum.info : Spectrum.accent)
                .multilineTextAlignment(.leading)
                .padding(.vertical, Spectrum.Space.xs)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    private var privacy: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.md) {
            rule(Spectrum.separator)
            HStack(alignment: .top, spacing: Spectrum.Space.sm) {
                Image(systemName: "checkmark.shield")
                    .foregroundStyle(Spectrum.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
                    Text("Privacy")
                        .fontWeight(.semibold)
                        .accessibilityAddTraits(.isHeader)
                    Text(privacyMessage)
                        .foregroundStyle(Spectrum.secondary)
                        .lineSpacing(2)
                        .frame(maxWidth: 500, alignment: .leading)
                }
            }
            .font(font(Spectrum.TypeSize.small))
        }
    }

    private var privacyMessage: String {
#if DEBUG && !FUSION_RELEASE_BUILD
        if model.isPreview {
            return "Home shows sample data. This preview sends no requests and stores nothing outside the app. ZIP codes entered for a local lookup are cleared when the lookup closes."
        }
#endif
        if model.usesLiveWeather {
            return "Fusion looks up ZIP codes on this Mac. Your ZIP code is never sent or saved. Your Fusion server stores the rounded Weather location, a schedule for older Nodes, and the latest result. The National Weather Service sees weather requests from your Node."
        }
        return "Fusion looks up ZIP codes on this Mac. Your ZIP code is never sent or saved. Your Fusion server stores the rounded Weather location, schedule, and latest result. The National Weather Service sees forecast requests from your Node."
    }

    private func rule(_ color: Color) -> some View {
        Rectangle()
            .fill(color)
            .frame(height: 1)
            .accessibilityHidden(true)
    }

    private func detailSheet(_ item: Detail) -> some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.lg) {
            switch item {
            case .source(let card):
                sheetText(model.source(card), message: sourceDetails(card))
            case .story(let index):
                if let story = stories.indices.contains(index) ? stories[index] : nil {
                    sheetText(story.title, message: storyCredit(story))
                    if let address = story.address {
                        Link("Open article", destination: address)
                            .accessibilityIdentifier("homeBrief.details.openArticle")
#if DEBUG && !FUSION_RELEASE_BUILD
                        if model.isPreview {
                            Text(verbatim: address.absoluteString)
                                .foregroundStyle(Spectrum.secondary)
                                .textSelection(.enabled)
                        }
#endif
                    } else {
                        Text(articleUnavailableMessage)
                        .foregroundStyle(Spectrum.secondary)
                    }
                }
            case .license:
                sheetText("Creative Commons Attribution 3.0", message: licenseMessage)
            }
            HStack {
                Spacer()
                Button("Done") { detail = nil }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("homeBrief.details.done")
            }
        }
        .font(font(Spectrum.TypeSize.body))
        .padding(Spectrum.Space.xl)
        .frame(width: 460)
        .background(Spectrum.raised)
        .foregroundStyle(Spectrum.text)
    }

    private func sheetText(_ title: String, message: String) -> some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
            Text(title)
                .font(font(Spectrum.TypeSize.heading, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Text(message).foregroundStyle(Spectrum.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func sourceDetails(_ card: HomeBriefCard) -> String {
#if DEBUG && !FUSION_RELEASE_BUILD
        if model.isPreview {
            return card == .goodNews
                ? "Global Voices is the selected Good news source. This preview shows invented stories and credits."
                : "This preview uses a simulated forecast and contacts no weather service."
        }
#endif
        if card == .goodNews {
            return "Good news comes from Global Voices. Opening an article takes you to the publisher’s website."
        }
        switch model.source(card) {
        case "MET Norway":
            return "This saved forecast came from MET Norway."
        case "National Weather Service":
            return model.usesLiveWeather
                ? "The selected Node requests current conditions and forecasts from the National Weather Service (NOAA)."
                : "The selected Node requests the forecast from the National Weather Service (NOAA)."
        default:
            return "The forecast provider is unavailable."
        }
    }

    private var articleUnavailableMessage: String {
#if DEBUG && !FUSION_RELEASE_BUILD
        if model.isPreview { return "This sample story illustrates how a Global Voices pick would appear." }
#endif
        return "Article link unavailable."
    }

    private var licenseMessage: String {
#if DEBUG && !FUSION_RELEASE_BUILD
        if model.isPreview {
            return "A published story’s license credits its author and translator when supplied. The stories shown here are samples."
        }
#endif
        return "Global Voices stories credit their authors and translators when supplied."
    }

    private func cardState(_ card: HomeBriefCard) -> CardState? {
        if model.isRemote {
            if card == .weather, model.usesLiveWeather, let status = model.liveWeatherStatus {
                return CardState(status)
            }
            let dailyWaiting = card == .weather ? waitingForDailyWeatherMessage : nil
            let reason = dailyWaiting ?? model.noResultReason(for: card)
            if model.expiredCards.contains(card) {
                let waiting = card == .weather && model.usesLiveWeather
                    ? "Waiting for the next update."
                    : "Waiting for the next scheduled update."
                return CardState("Update expired", reason ?? waiting)
            }
            switch model.result(for: card)?.value {
            case .none:
                if let dailyWaiting { return CardState(dailyWaiting) }
                return CardState("No brief yet", reason ?? "Waiting for the next update.")
            case .unavailable:
                return CardState(card == .weather ? "Forecast unavailable" : "Good news unavailable", reason)
            case .news(let articles) where articles.isEmpty:
                return CardState("No new picks")
            default:
                return nil
            }
        }
        return switch model.scenario {
        case .expired:
            CardState("Update expired", "Waiting for the next scheduled update.")
        case .nodeWaiting:
            CardState("Waiting for your Node", "Raven can run the update if your Node reconnects within the recovery window.")
        case .skipped:
            CardState("Today’s update was skipped.", "Raven will try again at the next scheduled time.")
        case .statusUnavailable:
            CardState("Update status unavailable")
        case .sourceUnavailable:
            CardState(card == .weather ? "Forecast unavailable" : "Good news unavailable")
        case .quiet where card == .goodNews:
            CardState("No new picks")
        case .noNode:
            CardState("Choose a Node to run this card.")
        default:
            model.settings(card).lastUpdate == .never ? CardState("No update yet") : nil
        }
    }

    private var waitingForDailyWeatherMessage: String? {
        guard let scheduled = model.waitingForDailyWeatherUpdate else { return nil }
        return "Waiting for the \(dailyClockTime(scheduled)) update"
    }

    private func dailyClockTime(_ timestamp: HomeBriefTimestamp) -> String {
        timestamp.formatted(.dateTime.hour().minute(), locale: locale, localTimeZone: localTimeZone)
    }

    private func lastUpdate(for card: HomeBriefCard) -> String {
        let update = model.settings(card).lastUpdate.formatted(locale: locale, localTimeZone: localTimeZone)
        return "Last update \(update)"
    }

    private func scheduledTime(for card: HomeBriefCard) -> String {
        model.settings(card).scheduledTime.formatted(.dateTime.year().month(.abbreviated).day().hour().minute(),
                                                     locale: locale, localTimeZone: localTimeZone)
    }

    #if DEBUG && !FUSION_RELEASE_BUILD
    private var sampleDate: Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar.date(from: DateComponents(year: 2026, month: 12, day: 27, hour: 12)) ?? .now
    }
    #endif

    private func storyCredit(_ story: Story) -> String {
        let publication: Date
#if DEBUG && !FUSION_RELEASE_BUILD
        publication = story.publication ?? Calendar.current.date(byAdding: .day, value: -story.daysBeforeBrief,
                                                                   to: sampleDate) ?? sampleDate
#else
        publication = story.publication ?? .now
#endif
        let date = publication.formatted(.dateTime.month(.abbreviated).day().year().locale(locale))
        let translator = story.translator.map { " · Translated by \($0)" } ?? ""
        return "\(date) · \(story.author)\(translator) · Global Voices"
    }

    private var typeScale: CGFloat {
        if dynamicTypeSize.isAccessibilitySize { return 1.5 }
        if dynamicTypeSize >= .xxxLarge { return 1.25 }
        if dynamicTypeSize >= .xLarge { return 1.12 }
        return 1
    }

    private func font(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size * typeScale, weight: weight)
    }

    private struct CardState {
        let title: String
        let message: String?

        init(_ title: String, _ message: String? = nil) {
            self.title = title
            self.message = message
        }
    }

    private struct Story {
        let title: String
        let region: String?
        let author: String
        let translator: String?
        let daysBeforeBrief: Int
        var publication: Date? = nil
        var address: URL? = nil
    }

    private var stories: [Story] {
#if DEBUG && !FUSION_RELEASE_BUILD
        if model.isPreview { return Self.sampleStories }
#endif
        guard case .news(let articles) = model.result(for: .goodNews)?.value else { return [] }
        return articles.map { article in
            Story(title: article.title, region: article.country, author: article.author,
                  translator: article.translator, daysBeforeBrief: 0,
                  publication: article.publishedAt, address: article.url)
        }
    }

    #if DEBUG && !FUSION_RELEASE_BUILD
    private static let sampleStories = [
        Story(
            title: "A library lends its first hundred tools",
            region: "Uruguay",
            author: "Sofía Duarte",
            translator: "Amelia Park",
            daysBeforeBrief: 2
        ),
        Story(
            title: "Students reopen a riverside walking path",
            region: "Japan",
            author: "Hana Mori",
            translator: nil,
            daysBeforeBrief: 3
        ),
    ]
    #endif

    private enum Detail: Identifiable {
        case source(HomeBriefCard)
        case story(Int)
        case license

        var id: String {
            switch self {
            case .source(.goodNews): "source.goodNews"
            case .source(.weather): "source.weather"
            case .story(let index): "story.\(index)"
            case .license: "license"
            }
        }
    }
}

private struct HomeBriefPrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(Spectrum.primaryButtonText)
            .padding(.horizontal, Spectrum.Space.md)
            .frame(minHeight: 32)
            .background(Spectrum.primaryButton, in: RoundedRectangle(cornerRadius: Spectrum.Radius.sm))
            .opacity(configuration.isPressed ? 0.86 : 1)
    }
}

enum HomeBriefPausedNews {
    static let message = "Good news is paused during this weather-only pilot."
}
