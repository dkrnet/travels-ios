// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// REQUIREMENTS: Before making non-trivial edits to this file, read requirements.md, README.md, and AGENTS.md.
import SwiftUI

#if canImport(TravelsCore)
import TravelsCore
#endif

struct SearchView: View {
    @EnvironmentObject private var model: TravelsModel
    @Environment(\.dismiss) private var dismiss
    @State private var term: String
    @State private var hasNote: Bool
    @State private var source: EventSource?
    @State private var useStartDate: Bool
    @State private var startDate: Date
    @State private var useEndDate: Bool
    @State private var endDate: Date
    @State private var placeMetadata: [TravelsStore.SearchPlaceMetadata] = []
    @State private var country: String?
    @State private var administrativeArea: String?
    @State private var subAdministrativeArea: String?
    @State private var locality: String?
    @State private var bodyOfWater: String?
    @State private var searchResultsScrollCommandID = UUID()
    @State private var isSearching = false
    @State private var shareItem: ShareItem?

    init(initialCriteria: SearchCriteria = SearchCriteria()) {
        // REGRESSION GUARD: restore the last confirmed search criteria so the form does not fall back to blank "Any" defaults every time the sheet opens.
        _term = State(initialValue: initialCriteria.term)
        _hasNote = State(initialValue: initialCriteria.hasNote)
        _source = State(initialValue: initialCriteria.source)
        _useStartDate = State(initialValue: initialCriteria.startDate != nil)
        _startDate = State(initialValue: initialCriteria.startDate ?? Calendar.current.startOfDay(for: Date()))
        _useEndDate = State(initialValue: initialCriteria.endDate != nil)
        _endDate = State(initialValue: {
            if let endDate = initialCriteria.endDate {
                return Calendar.current.date(byAdding: .day, value: -1, to: endDate) ?? Calendar.current.startOfDay(for: Date())
            }
            return Calendar.current.startOfDay(for: Date())
        }())
        _country = State(initialValue: initialCriteria.country)
        _administrativeArea = State(initialValue: initialCriteria.administrativeArea)
        _subAdministrativeArea = State(initialValue: initialCriteria.subAdministrativeArea)
        _locality = State(initialValue: initialCriteria.locality)
        _bodyOfWater = State(initialValue: initialCriteria.bodyOfWater)
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                List {
                    Section("Filters") {
                        TextField("Search text", text: $term)
                        Toggle("Has Note", isOn: $hasNote)
                        Picker("Source", selection: $source) {
                            Text("Any").tag(EventSource?.none)
                            ForEach(EventSource.allCases.filter { $0 != .invalid }, id: \.self) { source in
                                Text(source.displayName).tag(EventSource?.some(source))
                            }
                        }
                    }

                    Section("Date Range") {
                        Toggle("From Date", isOn: $useStartDate)
                        if useStartDate {
                            DatePicker("After", selection: $startDate, displayedComponents: .date)
                        }
                        Toggle("Before Date", isOn: $useEndDate)
                        if useEndDate {
                            DatePicker("Before", selection: $endDate, displayedComponents: .date)
                        }
                    }

                    Section("Place Filters") {
                        Picker("Country", selection: $country) {
                            Text("Any").tag(String?.none)
                            ForEach(placeOptions.countries, id: \.self) { value in
                                Text(value).tag(String?.some(value))
                            }
                        }
                        Picker("Administrative Area", selection: $administrativeArea) {
                            Text("Any").tag(String?.none)
                            ForEach(placeOptions.administrativeAreas, id: \.self) { value in
                                Text(value).tag(String?.some(value))
                            }
                        }
                        Picker("Sub-Administrative Area", selection: $subAdministrativeArea) {
                            Text("Any").tag(String?.none)
                            ForEach(placeOptions.subAdministrativeAreas, id: \.self) { value in
                                Text(value).tag(String?.some(value))
                            }
                        }
                        Picker("Locality", selection: $locality) {
                            Text("Any").tag(String?.none)
                            ForEach(placeOptions.localities, id: \.self) { value in
                                Text(value).tag(String?.some(value))
                            }
                        }
                        Picker("Body of Water", selection: $bodyOfWater) {
                            Text("Any").tag(String?.none)
                            ForEach(placeOptions.bodyOfWaters, id: \.self) { value in
                                Text(value).tag(String?.some(value))
                            }
                        }
                        Text("Place filters use exact matches from saved locations.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }

                    Section("Results") {
                        Color.clear
                            .frame(height: 1)
                            .id(resultsAnchorID)
                        if model.searchResults.isEmpty {
                            Text("Run a search to see matching events.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        } else {
                            // REGRESSION GUARD: keep export with the results so the primary
                            // Search action remains directly accessible in the toolbar.
                            Button {
                                if let url = model.exportSearchResultsGPX() {
                                    shareItem = ShareItem(url: url)
                                }
                            } label: {
                                Label("Export Results", systemImage: "square.and.arrow.up")
                            }

                            ForEach(model.searchResults) { detail in
                                EventRow(detail: detail, showsDate: true)
                                    .onTapGesture {
                                        if let id = detail.id {
                                            model.focusAfterCapture(eventID: id, timestamp: detail.event.timestamp)
                                        }
                                        dismiss()
                                    }
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .navigationTitle("Search")
                .task(id: placeMetadataQuerySignature) {
                    do {
                        try await Task.sleep(for: .milliseconds(100))
                    } catch {
                        return
                    }
                    await refreshPlaceMetadata()
                }
                .onChange(of: country) { _, _ in normalizePlaceSelections() }
                .onChange(of: administrativeArea) { _, _ in normalizePlaceSelections() }
                .onChange(of: subAdministrativeArea) { _, _ in normalizePlaceSelections() }
                .onChange(of: locality) { _, _ in normalizePlaceSelections() }
                .onChange(of: bodyOfWater) { _, _ in normalizePlaceSelections() }
                .task(id: searchResultsScrollCommandID) {
                    guard !model.searchResults.isEmpty else { return }
                    await Task.yield()
                    await MainActor.run {
                        withAnimation(.easeInOut(duration: 0.25)) {
                            proxy.scrollTo(resultsAnchorID, anchor: .top)
                        }
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        // REGRESSION GUARD: keep search as a visible button on the search screen so the user can run the query directly without hiding it inside an overflow menu.
                        Button("Search") {
                            let criteria = searchCriteria
                            Task {
                                isSearching = true
                                await model.search(criteria)
                                isSearching = false
                                searchResultsScrollCommandID = UUID()
                            }
                        }
                        .disabled(isSearching)
                    }
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button("Reset") {
                            clearFilters()
                        }
                    }
                }
            }
        }
        .sheet(item: $shareItem) { item in
            ShareSheet(items: [item.url])
        }
    }

    private let resultsAnchorID = "search-results-anchor"

    private var searchCriteria: SearchCriteria {
        SearchCriteria(
            term: term,
            startDate: useStartDate ? Calendar.current.startOfDay(for: startDate) : nil,
            endDate: useEndDate ? Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: endDate)) : nil,
            hasNote: hasNote,
            country: country,
            administrativeArea: administrativeArea,
            subAdministrativeArea: subAdministrativeArea,
            locality: locality,
            bodyOfWater: bodyOfWater,
            source: source
        )
    }

    private var placeMetadataQuerySignature: String {
        [
            term,
            hasNote ? "1" : "0",
            source.map { String($0.rawValue) } ?? "",
            useStartDate ? "1" : "0",
            startDate.formatted(.dateTime.year().month().day()),
            useEndDate ? "1" : "0",
            endDate.formatted(.dateTime.year().month().day()),
            model.settings.includeDemoData ? "1" : "0",
            String(model.events.count)
        ].joined(separator: "|")
    }

    private var placeOptions: SearchPlaceOptions {
        let countries = uniquePlaceValues(placeMetadata.map(\.country))
        let selectedCountry = validatedSelection(country, in: countries)
        let countryRows = placeMetadata.filter { selectedCountry == nil || $0.country == selectedCountry }
        let administrativeAreas = uniquePlaceValues(countryRows.map(\.administrativeArea))
        let selectedAdministrativeArea = validatedSelection(administrativeArea, in: administrativeAreas)
        let administrativeRows = countryRows.filter {
            selectedAdministrativeArea == nil || $0.administrativeArea == selectedAdministrativeArea
        }
        let subAdministrativeAreas = uniquePlaceValues(administrativeRows.map(\.subAdministrativeArea))
        let selectedSubAdministrativeArea = validatedSelection(subAdministrativeArea, in: subAdministrativeAreas)
        let subAdministrativeRows = administrativeRows.filter {
            selectedSubAdministrativeArea == nil || $0.subAdministrativeArea == selectedSubAdministrativeArea
        }
        let localities = uniquePlaceValues(subAdministrativeRows.map(\.locality))
        let selectedLocality = validatedSelection(locality, in: localities)
        let localityRows = subAdministrativeRows.filter { selectedLocality == nil || $0.locality == selectedLocality }
        let bodyOfWaters = uniquePlaceValues(localityRows.map { row in
            meaningfulText(row.inlandWater) ?? meaningfulText(row.ocean) ?? ""
        })

        return SearchPlaceOptions(
            countries: countries,
            administrativeAreas: administrativeAreas,
            subAdministrativeAreas: subAdministrativeAreas,
            localities: localities,
            bodyOfWaters: bodyOfWaters
        )
    }

    private func refreshPlaceMetadata() async {
        let metadata = await model.searchPlaceMetadata(matching: searchCriteria)
        guard !Task.isCancelled else { return }
        placeMetadata = metadata
        normalizePlaceSelections()
    }

    private func normalizePlaceSelections() {
        let options = placeOptions
        if let selected = country, !options.countries.contains(selected) {
            country = nil
            administrativeArea = nil
            subAdministrativeArea = nil
            locality = nil
            bodyOfWater = nil
        } else if let selected = administrativeArea, !options.administrativeAreas.contains(selected) {
            administrativeArea = nil
            subAdministrativeArea = nil
            locality = nil
            bodyOfWater = nil
        } else if let selected = subAdministrativeArea, !options.subAdministrativeAreas.contains(selected) {
            subAdministrativeArea = nil
            locality = nil
            bodyOfWater = nil
        } else if let selected = locality, !options.localities.contains(selected) {
            locality = nil
            bodyOfWater = nil
        } else if let selected = bodyOfWater, !options.bodyOfWaters.contains(selected) {
            bodyOfWater = nil
        }
    }

    private func uniquePlaceValues(_ values: [String]) -> [String] {
        Array(Set(values.compactMap(meaningfulText))).sorted()
    }

    private func meaningfulText(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func validatedSelection(_ value: String?, in options: [String]) -> String? {
        guard let value, options.contains(value) else { return nil }
        return value
    }

    private func clearFilters() {
        term = ""
        hasNote = false
        source = nil
        useStartDate = false
        useEndDate = false
        country = nil
        administrativeArea = nil
        subAdministrativeArea = nil
        locality = nil
        bodyOfWater = nil
        model.searchResults = []
        model.lastSearchCriteria = SearchCriteria()
    }
}
