import SwiftUI

// MARK: - DCA List View
struct DCAListView: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.colorScheme) var colorScheme
    @State private var viewModel = DCAViewModel()
    @State private var trackerViewModel = DCATrackerViewModel()
    @State private var showCreateSheet = false
    @State private var showCompleted = false
    @State private var selectedTab: DCATab = .reminders

    private var textPrimary: Color {
        AppColors.textPrimary(colorScheme)
    }

    private var cardBackground: Color {
        colorScheme == .dark ? Color(hex: "1F1F1F") : Color.white
    }

    enum DCATab: String, CaseIterable {
        case reminders = "Reminders"
        case plans = "DCA Plans"
    }

    var body: some View {
        ZStack {
            // Background
            (colorScheme == .dark ? Color(hex: "0F0F0F") : Color(hex: "F5F5F7"))
                .ignoresSafeArea()

            VStack(spacing: 0) {
                // Spells out the screen's central term in place. "DCA" is a
                // navigationTitle and can't carry a tap target, so the one
                // acronym a new user is most likely to stumble on would
                // otherwise be the only thing here they can't look up.
                HStack {
                    Text("Dollar-cost averaging")
                        .font(AppFonts.caption12)
                        .foregroundColor(AppColors.textSecondary)
                        .defineTerm("dca", screen: "dca", variant: .underline)
                    Spacer()
                }
                .padding(.horizontal, ArkSpacing.lg)
                .padding(.bottom, ArkSpacing.xs)

                // Tab selector
                HStack(spacing: ArkSpacing.xxs) {
                    ForEach(DCATab.allCases, id: \.self) { tab in
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                selectedTab = tab
                            }
                        } label: {
                            Text(tab.rawValue)
                                .font(AppFonts.body14Medium)
                                .foregroundColor(selectedTab == tab ? .white : textPrimary.opacity(0.6))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, ArkSpacing.xs)
                                .background(
                                    RoundedRectangle(cornerRadius: ArkSpacing.Radius.sm)
                                        .fill(selectedTab == tab ? AppColors.accent : Color.clear)
                                )
                        }
                    }
                }
                .padding(ArkSpacing.xxs)
                .background(
                    RoundedRectangle(cornerRadius: ArkSpacing.Radius.md)
                        .fill(AppColors.fillSecondary(colorScheme))
                )
                .padding(.horizontal, ArkSpacing.lg)
                .padding(.top, ArkSpacing.xs)

                // Content
                switch selectedTab {
                case .reminders:
                    remindersContent
                case .plans:
                    DCATrackerView(viewModel: trackerViewModel)
                }
            }
        }
        .navigationTitle("DCA")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button(action: {
                    if selectedTab == .plans {
                        trackerViewModel.showCreatePlan = true
                    } else {
                        showCreateSheet = true
                    }
                }) {
                    ZStack {
                        Circle()
                            .fill(colorScheme == .dark ? Color(hex: "2A2A2A") : Color(hex: "EAEAEA"))
                            .frame(width: 36, height: 36)

                        Image(systemName: "plus")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundColor(textPrimary)
                    }
                }
            }
        }
        #endif
        .sheet(isPresented: $showCreateSheet) {
            CreateDCASheetView(viewModel: viewModel)
        }
        .sheet(item: $viewModel.editingReminder) { reminder in
            EditDCASheetView(reminder: reminder, viewModel: viewModel)
        }
        .onAppear {
            Task {
                await viewModel.refresh()
                openPendingReminderIfNeeded()
            }
        }
    }

    /// If a DCA-reminder push asked for a specific reminder, open its editor once
    /// the list has loaded. Clears the pending id so it fires only once.
    private func openPendingReminderIfNeeded() {
        guard let rid = appState.pendingDCAReminderOpenId,
              let uuid = UUID(uuidString: rid) else { return }
        appState.pendingDCAReminderOpenId = nil
        if let reminder = viewModel.reminders.first(where: { $0.id == uuid }) {
            selectedTab = .reminders
            viewModel.editingReminder = reminder
        }
    }

    // MARK: - Reminders Content

    private var remindersContent: some View {
        ScrollView {
            VStack(spacing: 16) {
                // Upcoming section
                let upcoming = viewModel.activeReminders.sorted {
                    ($0.nextReminderDate ?? .distantFuture) < ($1.nextReminderDate ?? .distantFuture)
                }

                if !upcoming.isEmpty {
                    sectionHeader("Upcoming", count: upcoming.count)

                    ForEach(upcoming) { reminder in
                        DCAUnifiedCard(
                            reminder: reminder,
                            riskLevel: viewModel.riskLevel(for: reminder.symbol),
                            onEdit: { viewModel.editingReminder = reminder },
                            onMarkInvested: {
                                Task { await viewModel.markAsInvested(reminder) }
                            },
                            onSkip: {
                                Task { await viewModel.skipReminder(reminder) }
                            }
                        )
                    }
                }

                // Completed section
                let completed = viewModel.completedReminders
                if !completed.isEmpty {
                    Button {
                        withAnimation(.arkSpring) { showCompleted.toggle() }
                    } label: {
                        HStack {
                            Text("Completed")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundColor(textPrimary.opacity(0.6))

                            Text("\(completed.count)")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundColor(textPrimary.opacity(0.4))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(
                                    Capsule()
                                        .fill(colorScheme == .dark ? Color(hex: "2A2A2A") : Color(hex: "E8E8EA"))
                                )

                            Spacer()

                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(textPrimary.opacity(0.3))
                                .rotationEffect(.degrees(showCompleted ? 90 : 0))
                        }
                        .padding(.top, 8)
                    }
                    .buttonStyle(.plain)

                    if showCompleted {
                        ForEach(completed) { reminder in
                            DCAUnifiedCard(
                                reminder: reminder,
                                riskLevel: viewModel.riskLevel(for: reminder.symbol),
                                onEdit: { viewModel.editingReminder = reminder }
                            )
                            .opacity(0.7)
                        }
                    }
                }

                // Loading state
                if viewModel.isLoading && viewModel.reminders.isEmpty {
                    VStack(spacing: 12) {
                        ProgressView()
                            .controlSize(.regular)
                            .tint(AppColors.accent)
                        Text("Loading reminders...")
                            .font(.system(size: 14))
                            .foregroundColor(textPrimary.opacity(0.5))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 40)
                }

                // Empty state (only show after loading completes)
                if !viewModel.isLoading && viewModel.reminders.isEmpty && viewModel.riskBasedReminders.isEmpty {
                    EmptyStateView(
                        icon: "calendar.badge.clock",
                        title: "No DCA Reminders",
                        message: "Create your first DCA reminder to start building your investment strategy",
                        actionTitle: "Create Reminder",
                        action: { showCreateSheet = true }
                    )
                }

                Spacer(minLength: 100)
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
        }
        .refreshable {
            await viewModel.refresh()
        }
    }

    private func sectionHeader(_ title: String, count: Int) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(textPrimary.opacity(0.6))

            Text("\(count)")
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(textPrimary.opacity(0.4))
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(
                    Capsule()
                        .fill(colorScheme == .dark ? Color(hex: "2A2A2A") : Color(hex: "E8E8EA"))
                )

            Spacer()
        }
    }
}

#Preview {
    NavigationStack {
        DCAListView()
    }
}
