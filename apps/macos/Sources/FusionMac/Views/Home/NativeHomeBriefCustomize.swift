import SwiftUI

struct NativeHomeBriefCustomize: View {
    @Bindable var model: NativeHomeBrief
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var localTimeZone

    var body: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.lg) {
            header
            VStack(alignment: .leading, spacing: 0) {
                ForEach(HomeBriefCard.allCases) { card in
                    Rectangle()
                        .fill(Spectrum.separator)
                        .frame(height: 1)
                        .accessibilityHidden(true)
                    cardRow(card)
                        .padding(.vertical, Spectrum.Space.sm)
                        .disabled(model.confirmation != nil || model.isSaving || !model.canChangeSettings)
                    if card == .weather, model.confirmation == nil {
                        temperaturePicker
                            .padding(.bottom, Spectrum.Space.sm)
                    }
                }
            }

            if let confirmation = model.confirmation {
                HomeBriefReview(model: model, confirmation: confirmation)
                    .id("homeBrief.customize.review")
            } else {
                if let error = model.error {
                    Text(error)
                        .foregroundStyle(Spectrum.warning)
                        .accessibilityIdentifier("homeBrief.customize.error")
                }
                footer
            }
        }
        .homeBriefCustomizeFont(Spectrum.TypeSize.body)
        .foregroundStyle(Spectrum.text)
        .padding(Spectrum.Space.xl)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Spectrum.raised, in: .rect(cornerRadius: Spectrum.Radius.panel))
        .overlay {
            RoundedRectangle(cornerRadius: Spectrum.Radius.panel)
                .strokeBorder(Spectrum.separator, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("homeBrief.customize")
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
            HStack(alignment: .center, spacing: Spectrum.Space.sm) {
                Text("Customize Home")
                    .homeBriefCustomizeFont(Spectrum.TypeSize.heading, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Button(action: model.closeCustomize) {
                    Image(systemName: "xmark")
                        .homeBriefCustomizeFont(Spectrum.TypeSize.caption, weight: .medium)
                        .frame(minWidth: 16, minHeight: 22)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(model.isSaving)
                .accessibilityLabel("Close Customize")
                .accessibilityIdentifier("homeBrief.customize.close")
                .help("Close Customize")
            }
            Text("Choose what Raven can update.")
                .foregroundStyle(Spectrum.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func cardRow(_ card: HomeBriefCard) -> some View {
        let settings = model.settings(card)
        let identifier = card == .weather ? "weather" : "goodNews"
        let isPausedNews = card == .goodNews && model.isRemote
        let usesLiveWeather = card == .weather && model.usesLiveWeather

        return VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
            HStack(alignment: .top, spacing: Spectrum.Space.md) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(card.title)
                        .fontWeight(.semibold)
                        .accessibilityAddTraits(.isHeader)
                    if !isPausedNews {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: Spectrum.Space.sm) {
                                lastUpdate(settings, showsLiveWeatherReading: card == .weather && model.showsLiveWeatherReading)
                                customizeSource(card, identifier: identifier)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                lastUpdate(settings, showsLiveWeatherReading: card == .weather && model.showsLiveWeatherReading)
                                customizeSource(card, identifier: identifier)
                            }
                        }
                    }
                }
                Spacer(minLength: 0)
                Toggle(isOn: Binding(get: { model.settings(card).isOn }, set: { model.toggle(card, on: $0) })) {
                    Text(isPausedNews ? "Paused" : settings.isOn ? "On" : "Off")
                        .homeBriefCustomizeFont(Spectrum.TypeSize.small)
                        .foregroundStyle(Spectrum.secondary)
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(Spectrum.accent)
                .frame(minWidth: 38, minHeight: 32, alignment: .trailing)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityLabel(card.title)
                .accessibilityIdentifier("homeBrief.customize.\(identifier).toggle")
                .disabled(isPausedNews || (!settings.configured && !canConfigure(card)))
            }

            if card == .weather {
                if model.canConfigureWeather {
                    weatherLocation(settings.location, savedName: model.weatherPlaceName, configured: settings.configured)
                } else if let place = model.weatherPlaceName {
                    Text("Location: \(place)")
                        .homeBriefCustomizeFont(Spectrum.TypeSize.small)
                        .foregroundStyle(Spectrum.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("homeBrief.customize.weather.savedPlace")
                } else if model.isRemote && !settings.configured {
                    Text(model.managedNodes.isEmpty
                         ? "Connect a managed Node before setting up Weather."
                         : "Refresh settings before setting up Weather.")
                        .homeBriefCustomizeFont(Spectrum.TypeSize.small)
                        .foregroundStyle(Spectrum.secondary)
                        .accessibilityIdentifier("homeBrief.customize.weather.setupUnavailable")
                }
            }
            if isPausedNews {
                Text(HomeBriefPausedNews.message)
                    .homeBriefCustomizeFont(Spectrum.TypeSize.small)
                    .foregroundStyle(Spectrum.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                if settings.configured {
                    configuredDetails(settings, identifier: identifier, card: card, usesLiveWeather: usesLiveWeather)
                }
                if let attempt = settings.lastAttempt {
                    Text("Last attempt \(attempt.formatted(locale: locale, localTimeZone: localTimeZone))")
                        .homeBriefCustomizeFont(Spectrum.TypeSize.small)
                        .foregroundStyle(Spectrum.subtleText)
                        .accessibilityIdentifier("homeBrief.customize.\(identifier).lastAttempt")
                }
                if card == .weather, let scheduled = model.waitingForDailyWeatherUpdate {
                    Text("Waiting for the \(dailyClockTime(scheduled)) update")
                        .homeBriefCustomizeFont(Spectrum.TypeSize.small)
                        .foregroundStyle(Spectrum.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("homeBrief.customize.weather.waiting")
                } else if let reason = model.noResultReason(for: card) {
                    Text(verbatim: reason)
                        .homeBriefCustomizeFont(Spectrum.TypeSize.small)
                        .foregroundStyle(Spectrum.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("homeBrief.customize.\(identifier).noResultReason")
                }
            }
#if DEBUG && !FUSION_RELEASE_BUILD
            if card == .weather, !model.isRemote, model.isEditingLocation, model.confirmation == nil {
                HomeBriefLocationEditor(model: model)
                    .id("homeBrief.customize.location")
            }
#endif
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func canConfigure(_ card: HomeBriefCard) -> Bool {
        card == .weather ? model.canConfigureWeather : model.canConfigureNews
    }

    private func customizeSource(_ card: HomeBriefCard, identifier: String) -> some View {
        HomeBriefCustomizeSource(card: card, source: model.source(card), isRemote: model.isRemote,
                                 identifier: "homeBrief.customize.\(identifier).source")
    }

    private func lastUpdate(_ settings: HomeBriefCardSettings, showsLiveWeatherReading: Bool) -> some View {
        let update = showsLiveWeatherReading ? model.weatherSample?.updateTime : nil
        return Group {
            if let update {
                Text("Updated \(update.formatted(locale: locale, localTimeZone: localTimeZone))")
            } else {
                Text("Last update \(settings.lastUpdate.formatted(locale: locale, localTimeZone: localTimeZone))")
            }
        }
        .homeBriefCustomizeFont(Spectrum.TypeSize.small)
        .foregroundStyle(Spectrum.subtleText)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var temperaturePicker: some View {
        HStack(spacing: Spectrum.Space.sm) {
            Text("Temperature unit")
                .foregroundStyle(Spectrum.secondary)
                .accessibilityHidden(true)
            Picker("Temperature unit", selection: $model.temperatureUnit) {
                ForEach(HomeBriefTemperatureUnit.allCases, id: \.self) { unit in
                    Text(verbatim: unit.title).tag(unit)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.regular)
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityLabel("Temperature unit")
            .accessibilityIdentifier("homeBrief.customize.weather.temperatureUnit")
        }
        .homeBriefCustomizeFont(Spectrum.TypeSize.small)
    }

    private func weatherLocation(_ location: HomeBriefPlace?, savedName: String?, configured: Bool) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Spectrum.Space.sm) {
                weatherLocationContent(location, savedName: savedName, configured: configured)
            }
            VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
                weatherLocationContent(location, savedName: savedName, configured: configured)
            }
        }
        .homeBriefCustomizeFont(Spectrum.TypeSize.small)
    }

    @ViewBuilder
    private func weatherLocationContent(_ location: HomeBriefPlace?, savedName: String?, configured: Bool) -> some View {
        if let name = location?.label ?? savedName {
            Text("Location: \(name)")
                .foregroundStyle(Spectrum.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        if !model.isEditingLocation {
            let title = model.isRemote ? (configured ? "Change ZIP code" : "Set up Weather")
                : (configured ? "Change location" : "Choose location")
            Button(title, action: model.startLocation)
                .buttonStyle(.link)
                .foregroundStyle(Spectrum.accent)
                .accessibilityIdentifier("homeBrief.customize.weather.changeLocation")
        }
    }

    private func configuredDetails(_ settings: HomeBriefCardSettings, identifier: String, card: HomeBriefCard,
                                   usesLiveWeather: Bool) -> some View {
        let time = dailyClockTime(settings.scheduledTime)

        return VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Node: \(settings.node)")
                if usesLiveWeather {
                    Text("Updates about once an hour")
                } else if card == .weather && model.usesLiveWeatherProtocol {
                    if let notice = model.weatherDeliveryNotice {
                        Text(verbatim: notice)
                            .accessibilityIdentifier("homeBrief.customize.weather.dailyDelivery")
                    }
                    if settings.hasSavedSchedule {
                        if model.weatherDelivery == .daily {
                            Text("Daily at \(time)")
                        } else {
                            Text("Scheduled for \(time)")
                        }
                    }
                } else {
                    Text("Daily at \(time)")
                }
                if card == .weather, let timing = model.dailyWeatherTiming {
                    Text("Updates by \(dailyClockTime(timing.deadline))")
                        .accessibilityIdentifier("homeBrief.customize.weather.updateDeadline")
                }
            }
            .homeBriefCustomizeFont(Spectrum.TypeSize.small)
            .foregroundStyle(Spectrum.secondary)
            .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: Spectrum.Space.sm) {
                if !usesLiveWeather && model.canEdit(card) {
                    Button(card == .weather && model.usesLiveWeatherProtocol ? "Edit schedule" : "Edit") {
                        model.edit(card)
                    }
                    .accessibilityLabel("Edit \(card.title)")
                        .accessibilityIdentifier("homeBrief.customize.\(identifier).edit")
                }
                Button("Remove card") { model.remove(card) }
                    .accessibilityLabel("Remove \(card.title) card")
                    .accessibilityIdentifier("homeBrief.customize.\(identifier).remove")
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
        }
    }

    private func dailyClockTime(_ timestamp: HomeBriefTimestamp) -> String {
        timestamp.formatted(.dateTime.hour().minute(), locale: locale, localTimeZone: localTimeZone)
    }

    private var footer: some View {
        HStack(spacing: Spectrum.Space.sm) {
            if model.isRemote && !model.canChangeSettings {
                Button("Refresh settings", action: model.retry)
                    .buttonStyle(.bordered)
            }
#if DEBUG && !FUSION_RELEASE_BUILD
            if model.isPreview {
                Button("Turn off Home", action: model.requestHomeOff)
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("homeBrief.customize.turnOff")
            }
#endif
            Button("Done", action: model.closeCustomize)
                .buttonStyle(.borderedProminent)
                .tint(Spectrum.primaryButton)
                .accessibilityIdentifier("homeBrief.customize.done")
        }
        .controlSize(.large)
        .disabled(model.isSaving)
    }
}

private struct HomeBriefCustomizeSource: View {
    let card: HomeBriefCard
    let source: String
    let isRemote: Bool
    let identifier: String
    @State private var showsAttribution = false

    var body: some View {
        Button {
            showsAttribution = true
        } label: {
            Text("Source: \(Text(source).foregroundStyle(Spectrum.accent))")
                .multilineTextAlignment(.leading)
        }
        .buttonStyle(.link)
        .homeBriefCustomizeFont(Spectrum.TypeSize.small)
        .foregroundStyle(Spectrum.subtleText)
        .accessibilityIdentifier(identifier)
        .popover(isPresented: $showsAttribution, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
                Text(source)
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                if card == .weather {
                    if source == "Weather provider unavailable" {
                        Text("Provider details are unavailable.")
                    } else {
                        let credit = source == "MET Norway" ? source : "National Weather Service (NOAA)"
                        Text(forecastDescription(credit))
                    }
                } else {
                    Text(newsDescription)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(Spectrum.Space.lg)
            .frame(width: 280, alignment: .leading)
            .accessibilityIdentifier("\(identifier).attribution")
        }
    }

    private func forecastDescription(_ credit: String) -> String {
#if DEBUG && !FUSION_RELEASE_BUILD
        if !isRemote { return "Forecast reference: \(credit). This preview displays sample forecast values." }
#endif
        return "Forecast source: \(credit)."
    }

    private var newsDescription: String {
#if DEBUG && !FUSION_RELEASE_BUILD
        if !isRemote { return "Publisher: Global Voices. This preview displays sample headlines." }
#endif
        return "Publisher: Global Voices. Stories credit their authors and translators when supplied."
    }
}

#if DEBUG && !FUSION_RELEASE_BUILD
private struct HomeBriefLocationEditor: View {
    @Bindable var model: NativeHomeBrief

    var body: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
            Text("City or ZIP code")
                .homeBriefCustomizeFont(Spectrum.TypeSize.control, weight: .semibold)
                .accessibilityHidden(true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Spectrum.Space.sm) {
                    queryField.frame(minWidth: 164)
                    findButton
                }
                VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
                    queryField
                    findButton
                }
            }
            Text("For places outside the US, enter a city name.")
                .homeBriefCustomizeFont(Spectrum.TypeSize.small)
                .foregroundStyle(Spectrum.secondary)
                .fixedSize(horizontal: false, vertical: true)
            lookupResult
            HomeBriefPreviewLocationPrivacy()
            HStack(spacing: Spectrum.Space.sm) {
                Button("Save location", action: model.saveLocation)
                    .buttonStyle(.borderedProminent)
                    .tint(Spectrum.primaryButton)
                    .disabled(!hasMatch)
                    .accessibilityIdentifier("homeBrief.customize.location.save")
                Button("Cancel", action: model.cancelLocation)
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("homeBrief.customize.location.cancel")
            }
            .controlSize(.large)
        }
        .frame(maxWidth: 520, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("homeBrief.customize.location")
    }

    private var queryField: some View {
        TextField("City or ZIP code", text: $model.query, prompt: Text("Enter a city or US ZIP code"))
            .textFieldStyle(.roundedBorder)
            .controlSize(.large)
            .onSubmit(model.findPlace)
            .accessibilityIdentifier("homeBrief.customize.location.query")
    }

    private var findButton: some View {
        Button("Find place", action: model.findPlace)
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .accessibilityIdentifier("homeBrief.customize.location.find")
    }

    @ViewBuilder
    private var lookupResult: some View {
        switch model.lookup {
        case .idle:
            EmptyView()
        case .match(let place):
            result("Found place", detail: place.label)
        case .choices(let places):
            VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
                Text("Choose a place")
                    .homeBriefCustomizeFont(Spectrum.TypeSize.control, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
                ForEach(Array(places.enumerated()), id: \.element.id) { index, place in
                    Button {
                        model.choosePlace(place)
                    } label: {
                        Text(place.label)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .accessibilityIdentifier("homeBrief.customize.location.place.\(index)")
                }
            }
        case .invalidZIP:
            result("Enter a 5-digit US ZIP code.", warning: true)
        case .unknownZIP:
            result("ZIP code not found.", detail: "Check the ZIP code or enter a city name.", warning: true)
        case .unknownCity:
            result("No matching city.", detail: "Check the spelling or try another city.", warning: true)
        }
    }

    private func result(_ title: String, detail: String? = nil, warning: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
            Text(title)
                .homeBriefCustomizeFont(Spectrum.TypeSize.control, weight: .semibold)
                .foregroundStyle(warning ? Spectrum.warning : Spectrum.text)
            if let detail {
                Text(detail)
                    .foregroundStyle(Spectrum.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(Spectrum.Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Spectrum.field, in: .rect(cornerRadius: Spectrum.Radius.md))
        .overlay {
            RoundedRectangle(cornerRadius: Spectrum.Radius.md)
                .strokeBorder(Spectrum.separator, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("homeBrief.customize.location.result")
    }

    private var hasMatch: Bool {
        if case .match = model.lookup { return true }
        return false
    }
}

private struct HomeBriefPreviewLocationPrivacy: View {
    var body: some View {
        Text("Your city or ZIP code is used for local lookup and discarded when the editor closes. The confirmed place stays in memory for this preview.")
            .homeBriefCustomizeFont(Spectrum.TypeSize.small)
            .foregroundStyle(Spectrum.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
#endif

private struct HomeBriefReview: View {
    @Bindable var model: NativeHomeBrief
    let confirmation: HomeBriefConfirmation
    @AccessibilityFocusState private var headingFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.md) {
            Text(confirmation.title)
                .homeBriefCustomizeFont(Spectrum.TypeSize.heading, weight: .semibold)
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($headingFocused)
                .onAppear { headingFocused = true }
            reviewDetails
            if !isWeatherSetup { reviewError }
            HStack(spacing: Spectrum.Space.sm) {
                Button(model.isSaving ? "Saving…" : confirmation.submitTitle, action: model.confirm)
                    .buttonStyle(.borderedProminent)
                    .tint(Spectrum.primaryButton)
                    .disabled(model.isSaving || (model.isRemote && !model.canChangeSettings) || (needsNode && !hasChosenNode) ||
                              (isWeatherSetup && (model.weatherZIPListState != .ready || model.isReadingWeatherNodes)))
                    .accessibilityIdentifier("homeBrief.customize.review.confirm")
                Button("Cancel", action: model.cancelConfirmation)
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("homeBrief.customize.review.cancel")
            }
            .controlSize(.large)
            .disabled(model.isSaving)
        }
        .padding(Spectrum.Space.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Spectrum.field, in: .rect(cornerRadius: Spectrum.Radius.md))
        .overlay {
            RoundedRectangle(cornerRadius: Spectrum.Radius.md)
                .strokeBorder(Spectrum.separator, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("homeBrief.customize.review")
    }

    @ViewBuilder
    private var reviewDetails: some View {
        switch confirmation {
        case .edit(let card) where model.isRemote:
            HomeBriefCustomizeSource(card: card, source: model.source(card), isRemote: true,
                                     identifier: "homeBrief.customize.review.source")
            scheduleFields(includeNode: false)
            if !model.settings(card).isOn {
                Text("This card will stay paused.")
            }
            if card == .weather {
                Text("This changes only the schedule. Weather keeps its saved location.")
                    .foregroundStyle(Spectrum.secondary)
            }
            privacyDetails
        case .enable(.weather) where isWeatherSetup:
            HomeBriefCustomizeSource(card: .weather, source: HomeBriefWeatherProvider.nws.title,
                                     isRemote: true, identifier: "homeBrief.customize.review.source")
            let usesLiveWeather = model.usesLiveWeather(for: model.proposedNodeID)
            scheduleFields(includeNode: true, includeZIP: true,
                           includeSchedule: !model.isReadingWeatherNodes && !usesLiveWeather)
            if model.isReadingWeatherNodes {
                Text("Checking Raven Nodes…")
                    .homeBriefCustomizeFont(Spectrum.TypeSize.small)
                    .foregroundStyle(Spectrum.secondary)
            }
            Text(usesLiveWeather
                 ? "Your ZIP code is looked up on this Mac and never sent or saved. Weather uses the rounded location sent to your Fusion server."
                 : "Your ZIP code is looked up on this Mac and never sent or saved. The forecast uses the rounded location sent to your Fusion server.")
                .homeBriefCustomizeFont(Spectrum.TypeSize.small)
                .foregroundStyle(Spectrum.secondary)
                .fixedSize(horizontal: false, vertical: true)
            privacyDetails
        case .enable(let card), .edit(let card):
            HomeBriefCustomizeSource(card: card, source: model.source(card, place: model.reviewedWeatherPlace),
                                     isRemote: model.isRemote,
                                     identifier: "homeBrief.customize.review.source")
            scheduleFields(includeNode: true)
#if DEBUG && !FUSION_RELEASE_BUILD
            if card == .weather, !model.isRemote {
                if let location = model.reviewedWeatherPlace {
                    Text("Location: \(location.label)")
                }
                HomeBriefPreviewLocationPrivacy()
            }
#endif
            privacyDetails
        case .location:
#if DEBUG && !FUSION_RELEASE_BUILD
            if !model.isRemote {
                if case .match(let place) = model.lookup {
                    VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
                        Text("Found place").fontWeight(.semibold)
                        Text(place.label).foregroundStyle(Spectrum.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("homeBrief.customize.review.place")
                    HomeBriefCustomizeSource(card: .weather, source: model.source(.weather, place: place),
                                             isRemote: false, identifier: "homeBrief.customize.review.source")
                }
                HomeBriefPreviewLocationPrivacy()
                privacyDetails
            }
#else
            EmptyView()
#endif
        case .resume(let card):
            let setting = model.settings(card)
            if card == .weather && model.usesLiveWeatherProtocol && model.weatherDelivery != .daily {
                Text("Resume weather updates on \(setting.node).")
            } else {
                let time = setting.scheduledTime.formatted(.dateTime.hour().minute(),
                                                           locale: .current, localTimeZone: .current)
                Text("Resume daily at \(time) on \(setting.node).")
            }
        case .pause:
            Text("Its settings stay available in Customize.")
        case .remove:
            Text(removeDescription)
        case .homeOff:
            Text("Home won’t update anything. You can turn it back on when you’re ready.")
        }
    }

    private func scheduleFields(includeNode: Bool, includeZIP: Bool = false,
                                includeSchedule: Bool = true) -> some View {
        Grid(alignment: .leading, horizontalSpacing: Spectrum.Space.md, verticalSpacing: Spectrum.Space.sm) {
            if includeNode {
                GridRow {
                    Text(includeZIP ? "Raven Node" : "Node")
                    if model.isRemote {
                        if model.managedNodes.isEmpty {
                            Text("No managed Node available")
                                .foregroundStyle(Spectrum.secondary)
                        } else {
                            Picker(includeZIP ? "Raven Node" : "Node", selection: $model.proposedNodeID) {
                                Text("Choose a Node").tag(nil as UUID?)
                                ForEach(model.managedNodes) { node in
                                    Text(verbatim: node.name).tag(node.id as UUID?)
                                }
                            }
                            .labelsHidden()
                            .accessibilityIdentifier("homeBrief.customize.review.node")
                        }
                    } else {
#if DEBUG && !FUSION_RELEASE_BUILD
                        Picker("Node", selection: $model.proposedNode) {
                            Text("Sample Node").tag("Sample Node")
                            Text("Sample Backup Node").tag("Sample Backup Node")
                        }
                        .labelsHidden()
                        .accessibilityIdentifier("homeBrief.customize.review.node")
#else
                        EmptyView()
#endif
                    }
                }
            }
            if includeZIP {
                GridRow(alignment: .top) {
                    Text("US ZIP code")
                        .padding(.top, 3)
                        .accessibilityHidden(true)
                    weatherZIPField
                }
            }
            if includeSchedule {
                GridRow {
                    Text(includeZIP ? "Time" : "Daily at")
                    DatePicker(includeZIP ? "Time" : "Daily at", selection: $model.proposedTime, displayedComponents: .hourAndMinute)
                        .environment(\.timeZone, TimeZone(identifier: model.proposedZone) ?? .current)
                        .labelsHidden()
                        .accessibilityIdentifier("homeBrief.customize.review.time")
                }
                GridRow {
                    Text("Time zone")
                    Picker("Time zone", selection: $model.proposedZone) {
                        ForEach(zones, id: \.self) { zone in
                            Text(verbatim: zone).tag(zone)
                        }
                    }
                    .labelsHidden()
                    .accessibilityIdentifier("homeBrief.customize.review.zone")
                }
            }
        }
        .controlSize(.regular)
    }

    private var weatherZIPField: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
            TextField("US ZIP code", text: $model.weatherZIP, prompt: Text(""))
                .labelsHidden()
                .accessibilityLabel("US ZIP code")
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .frame(maxWidth: 120, alignment: .leading)
                .disabled(model.weatherZIPListState != .ready)
                .accessibilityIdentifier("homeBrief.customize.review.zip")
            Group {
                switch model.weatherZIPListState {
                case .idle, .loading:
                    ProgressView("Loading the local ZIP list…")
                        .controlSize(.small)
                case .unavailable:
                    Text("The local ZIP list isn’t available on this Mac.")
                case .ready:
                    if model.weatherZIPMatches {
                        Text("ZIP code found. Raven will use its approximate location.")
                    }
                    Text("Approximate locations use the U.S. Census Bureau’s 2025 Gazetteer.")
                }
            }
            .homeBriefCustomizeFont(Spectrum.TypeSize.small)
            .foregroundStyle(Spectrum.secondary)
            .fixedSize(horizontal: false, vertical: true)
            reviewError
        }
    }

    @ViewBuilder
    private var reviewError: some View {
        if let error = model.error {
            Text(error)
                .foregroundStyle(Spectrum.warning)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("homeBrief.customize.error")
        }
    }

    private var isWeatherSetup: Bool { model.isRemote && confirmation == .enable(.weather) }

    private var zones: [String] {
#if DEBUG && !FUSION_RELEASE_BUILD
        if model.isPreview {
            return ["America/Los_Angeles", "America/New_York", "Europe/London"]
        }
#endif
        return Set(TimeZone.knownTimeZoneIdentifiers + ["UTC", model.proposedZone]).sorted()
    }

    private var privacyDetails: some View {
        DisclosureGroup("Privacy details") {
            Text(privacyDescription)
                .padding(.top, Spectrum.Space.xs)
                .foregroundStyle(Spectrum.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .homeBriefCustomizeFont(Spectrum.TypeSize.small)
        .accessibilityIdentifier("homeBrief.customize.review.privacy")
    }

    private var removeDescription: String {
#if DEBUG && !FUSION_RELEASE_BUILD
        if model.isPreview { return "This deletes its settings and latest result from this preview." }
#endif
        return "This deletes the card’s settings and latest result from your Fusion server."
    }

    private var privacyDescription: String {
#if DEBUG && !FUSION_RELEASE_BUILD
        if model.isPreview { return "This preview uses sample data on this Mac. Card settings stay in memory for this preview." }
#endif
        return "This change is saved on your Fusion server. Brief results are kept on the server for up to 48 hours."
    }

    private var needsNode: Bool {
        guard model.isRemote, let confirmation = model.confirmation else { return false }
        if case .enable = confirmation { return true }
        return false
    }

    private var hasChosenNode: Bool {
        guard let id = model.proposedNodeID else { return false }
        return model.managedNodes.contains { $0.id == id }
    }
}

private struct HomeBriefCustomizeFont: ViewModifier {
    @ScaledMetric(relativeTo: .body) private var scale: CGFloat = 1
    let size: CGFloat
    let weight: Font.Weight

    func body(content: Content) -> some View {
        content.font(.system(size: size * scale, weight: weight))
    }
}

private extension View {
    func homeBriefCustomizeFont(_ size: CGFloat, weight: Font.Weight = .regular) -> some View {
        modifier(HomeBriefCustomizeFont(size: size, weight: weight))
    }
}
