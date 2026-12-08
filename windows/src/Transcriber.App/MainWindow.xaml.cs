using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Transcriber.App.ViewModels;
using Transcriber.Core;
using Windows.ApplicationModel.DataTransfer;
using Windows.Media.Core;
using Windows.Media.Playback;
using Windows.Storage;
using Windows.Storage.Pickers;

namespace Transcriber.App;

public sealed partial class MainWindow : Window
{
    public LibraryViewModel Vm { get; }
    private ToolPaths _tools;
    private readonly TranscriptionSettings _settings;
    private readonly DispatcherTimer _recordingTimer = new() { Interval = TimeSpan.FromMilliseconds(200) };
    private readonly DispatcherTimer _meterTimer = new() { Interval = TimeSpan.FromMilliseconds(33) };
    private long _lastMeterTick;
    private readonly MediaPlayer _audioMediaPlayer = new() { AutoPlay = false, Volume = 1.0 };
    private RecordingSession? _recording;
    private int _detailVersion;
    private bool _allowClose;
    private bool _closeCancellationInProgress;
    private bool _onboardingShown;
    private IReadOnlyList<ReadableTranscriptBlock> _readableBlocks = [];
    private readonly List<Button> _timestampButtons = [];
    private readonly List<TextBlock> _paragraphTexts = [];
    private IReadOnlyList<TranscriptMatch> _searchMatches = [];
    private int _activeSearchMatch = -1;
    private readonly DispatcherTimer _playbackTimer = new() { Interval = TimeSpan.FromMilliseconds(250) };
    private bool _updatingPlayback;
    private Guid? _editingTitleId;
    private static readonly ModelDownloader ModelDownloads = new(new HttpClient { Timeout = Timeout.InfiniteTimeSpan });
    private CancellationTokenSource? _modelDownloadCancellation;
    private TaskCompletionSource? _modelDownloadCompletion;

    private const string VadFile = "ggml-silero-v5.1.2.bin";

    public MainWindow()
    {
        // The managed library lives under LocalAppData; bundled tools/models sit beside the app.
        var libraryRoot = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Transcriber", "Library");
        Vm = new LibraryViewModel(new LibraryStore(libraryRoot));
        _settings = TranscriptionSettings.Load();
        _tools = ToolPaths.FromAppDirectory(
            AppContext.BaseDirectory, TranscriptionModels.Get(_settings.Quality).FileName, VadFile);

        InitializeComponent();
        Title = $"Transcriber {typeof(MainWindow).Assembly.GetName().Version?.ToString(3)}";
        AppWindow.SetIcon(Path.Combine(AppContext.BaseDirectory, "Assets", "Transcriber.ico"));
        AudioPlayer.SetMediaPlayer(_audioMediaPlayer);
        _playbackTimer.Tick += (_, _) => RefreshPlayback();
        _playbackTimer.Start();
        RootGrid.SizeChanged += (_, _) => RefreshDocumentLayout();
        Closed += (_, _) => _playbackTimer.Stop();
        _audioMediaPlayer.MediaFailed += AudioMediaPlayer_MediaFailed;
        Closed += (_, _) => _audioMediaPlayer.Dispose();
        _recordingTimer.Tick += (_, _) => RefreshRecordingUi();
        _meterTimer.Tick += (_, _) => RefreshMicrophoneMeter();
        Closed += (_, _) => { _meterTimer.Stop(); _recordingTimer.Stop(); };
        AppWindow.Closing += AppWindow_Closing;
        NavList.SelectedIndex = 0;   // "All"
        UpdateDetail(null);
    }

    private async void AppWindow_Closing(
        Microsoft.UI.Windowing.AppWindow sender,
        Microsoft.UI.Windowing.AppWindowClosingEventArgs args)
    {
        if (_allowClose) return;
        if (_modelDownloadCancellation is { } downloadCancellation)
        {
            args.Cancel = true;
            downloadCancellation.Cancel();
            if (_closeCancellationInProgress) return;
            _closeCancellationInProgress = true;
            if (_modelDownloadCompletion is { } completion) await completion.Task;
            _allowClose = true;
            Close();
            return;
        }
        if (_recording?.State is RecordingState.Recording or RecordingState.Paused or RecordingState.Finalizing)
        {
            args.Cancel = true;
            Vm.StatusMessage = "Stop or discard the recording before closing Transcriber.";
            RecordingWarningText.Text = Vm.StatusMessage;
            return;
        }
        if (!Vm.IsBusy) return;

        args.Cancel = true;
        if (_closeCancellationInProgress) return;
        _closeCancellationInProgress = true;
        Vm.CancelProcessing();
        Vm.StatusMessage = "Stopping transcription before closing…";
        await Vm.WaitForProcessingAsync();
        _allowClose = true;
        Close();
    }

    // MARK: - Sidebar selection & drop

    private void NavList_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (NavList.SelectedItem is NavNode node) Vm.Selection = node.Selection;
    }

    private void Nav_DragOver(object sender, DragEventArgs e)
    {
        if ((sender as FrameworkElement)?.DataContext is NavNode node && node.AcceptsDrop)
        {
            e.AcceptedOperation = DataPackageOperation.Move;
            e.DragUIOverride.Caption = $"Move to {node.Title}";
        }
    }

    private async void Nav_Drop(object sender, DragEventArgs e)
    {
        if ((sender as FrameworkElement)?.DataContext is not NavNode node || !node.AcceptsDrop) return;
        if (!e.DataView.Contains(StandardDataFormats.Text)) return;
        var text = await e.DataView.GetTextAsync();
        if (Guid.TryParse(text, out var itemId)) Vm.MoveItem(itemId, node.ProjectId);
    }

    // MARK: - Transcript list selection & drag

    private void ItemsList_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        Vm.SelectedItem = ItemsList.SelectedItem as TranscriptItemViewModel;
        UpdateDetail(Vm.SelectedItem);
    }

    private void BackToLibrary_Click(object sender, RoutedEventArgs e)
    {
        ItemsList.SelectedItem = null;
        Vm.SelectedItem = null;
        UpdateDetail(null);
    }

    private void MatterBreadcrumb_Click(object sender, RoutedEventArgs e)
    {
        var project = Vm.SelectedItem?.Item.ProjectId;
        BackToLibrary_Click(sender, e);
        NavList.SelectedItem = Vm.Nav.FirstOrDefault(n => n.Selection.Kind ==
            (project is null ? LibrarySelectionKind.Unsorted : LibrarySelectionKind.Project) && n.ProjectId == project);
    }

    private void RefreshDocumentLayout()
    {
        var reading = Vm.SelectedItem is not null;
        SidebarPane.Visibility = reading ? Visibility.Collapsed : Visibility.Visible;
        SidebarColumn.Width = new GridLength(reading ? 0 : RootGrid.ActualWidth < 1050 ? 160 : 220);
        var wide = RootGrid.ActualWidth >= 1100;
        Grid.SetRow(DetailActions, wide ? 0 : 1);
        Grid.SetColumn(DetailActions, wide ? 1 : 0);
        Grid.SetColumnSpan(DetailActions, wide ? 1 : 2);
        ContextColumn.Width = new GridLength(RootGrid.ActualWidth < 1000 ? 260 : 300);
    }

    private void RefreshPlayback()
    {
        var session = _audioMediaPlayer.PlaybackSession;
        var ready = _audioMediaPlayer.Source is not null && session.NaturalDuration.TotalSeconds > 0 && !PlaybackError.IsOpen;
        foreach (var control in PlaybackControls.Children.OfType<Control>()) control.IsEnabled = ready;
        _updatingPlayback = true;
        PlaybackSeek.Maximum = Math.Max(1, session.NaturalDuration.TotalSeconds);
        PlaybackSeek.Value = Math.Min(PlaybackSeek.Maximum, session.Position.TotalSeconds);
        _updatingPlayback = false;
        PlaybackClock.Text = $"{Timecode.Label(session.Position.TotalSeconds)} / {Timecode.Label(session.NaturalDuration.TotalSeconds)}";
        PlayButton.Content = session.PlaybackState == MediaPlaybackState.Playing ? "Ⅱ" : "▶";
    }

    private void PlayPause_Click(object sender, RoutedEventArgs e)
    {
        if (_audioMediaPlayer.PlaybackSession.PlaybackState == MediaPlaybackState.Playing) _audioMediaPlayer.Pause();
        else _audioMediaPlayer.Play();
        RefreshPlayback();
    }

    private void PlaybackSeek_ValueChanged(object sender, Microsoft.UI.Xaml.Controls.Primitives.RangeBaseValueChangedEventArgs e)
    {
        if (!_updatingPlayback && _audioMediaPlayer.Source is not null)
            _audioMediaPlayer.PlaybackSession.Position = TimeSpan.FromSeconds(e.NewValue);
    }

    private void SkipBack_Click(object sender, RoutedEventArgs e) => SkipAudio(-5);
    private void SkipForward_Click(object sender, RoutedEventArgs e) => SkipAudio(5);
    private void SkipAudio(double delta)
    {
        var session = _audioMediaPlayer.PlaybackSession;
        session.Position = TimeSpan.FromSeconds(Math.Clamp(session.Position.TotalSeconds + delta, 0, session.NaturalDuration.TotalSeconds));
        RefreshPlayback();
    }

    private void RenderParagraphs()
    {
        TranscriptParagraphs.Children.Clear();
        _timestampButtons.Clear();
        _paragraphTexts.Clear();
        foreach (var block in _readableBlocks)
        {
            var row = new Grid { ColumnSpacing = 16 };
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(74) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            var time = new Button
            {
                Style = (Style)Application.Current.Resources["LedgerTimestamp"],
                Content = block.Timestamp, FontFamily = new Microsoft.UI.Xaml.Media.FontFamily("Consolas"),
                Padding = new Thickness(4, 6, 4, 6), VerticalAlignment = VerticalAlignment.Top,
                Background = new Microsoft.UI.Xaml.Media.SolidColorBrush(Microsoft.UI.Colors.Transparent),
                BorderThickness = new Thickness(0), FontSize = 12,
                IsEnabled = block.Start is not null && _audioMediaPlayer.Source is not null,
            };
            ToolTipService.SetToolTip(time, block.Start is null ? "No timestamp available" : $"Play from {block.Timestamp}");
            if (block.Start is { } start)
            {
                _timestampButtons.Add(time);
                time.Click += (_, _) =>
                {
                    if (_audioMediaPlayer.Source is null) return;
                    _audioMediaPlayer.PlaybackSession.Position = TimeSpan.FromSeconds(start);
                    _audioMediaPlayer.Play();
                };
            }
            row.Children.Add(time);
            var paragraph = new StackPanel { Spacing = 6 };
            if (!string.IsNullOrEmpty(block.Speaker)) paragraph.Children.Add(new TextBlock
            {
                Style = SpeakerStyle(block.Speaker),
                Text = ParticipantLabel(block.Speaker).ToUpperInvariant(), FontSize = 11, CharacterSpacing = 80, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
                TextWrapping = TextWrapping.Wrap,
            });
            var text = new TextBlock
            {
                Text = block.Text, FontFamily = new Microsoft.UI.Xaml.Media.FontFamily("Georgia"),
                FontSize = 16, LineHeight = 28, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true,
            };
            paragraph.Children.Add(text);
            _paragraphTexts.Add(text);
            Grid.SetColumn(paragraph, 1);
            row.Children.Add(paragraph);
            TranscriptParagraphs.Children.Add(row);
        }
        RefreshTranscriptSearch();
    }

    private string? ParticipantRole(string speaker) => Vm.SelectedItem?.Item.ParticipantRoles.GetValueOrDefault(speaker);

    private string ParticipantLabel(string speaker) => ParticipantRole(speaker) is { } role ? $"{speaker} · {role}" : speaker;

    private Style SpeakerStyle(string speaker) => (Style)Application.Current.Resources[ParticipantRole(speaker) switch
    {
        "Counsel" => "LedgerSpeaker",
        "Client" => "LedgerClientSpeaker",
        _ => "LedgerUnassignedSpeaker",
    }];

    private void RenderParticipants()
    {
        ParticipantsList.Children.Clear();
        var speakers = (Vm.SelectedItem?.Item.Speakers ?? []).Concat(_readableBlocks.Select(block => block.Speaker))
            .Where(speaker => speaker.Length > 0).Distinct().ToList();
        foreach (var speaker in speakers)
            ParticipantsList.Children.Add(new TextBlock
            {
                Text = ParticipantLabel(speaker), Style = SpeakerStyle(speaker), TextWrapping = TextWrapping.Wrap,
            });
        if (speakers.Count == 0) ParticipantsList.Children.Add(new TextBlock
        {
            Text = "Participants have not been identified.", TextWrapping = TextWrapping.Wrap,
        });
    }

    private void TranscriptSearch_TextChanged(object sender, TextChangedEventArgs e) => RefreshTranscriptSearch();

    private void RefreshTranscriptSearch()
    {
        if (TranscriptSearchBox is null || SearchMatchCount is null) return;
        _searchMatches = TranscriptSearch.Find(_readableBlocks, TranscriptSearchBox.Text);
        _activeSearchMatch = _searchMatches.Count > 0 ? 0 : -1;
        HighlightSearchMatches();
    }

    private void HighlightSearchMatches()
    {
        foreach (var text in _paragraphTexts) text.TextHighlighters.Clear();
        for (var index = 0; index < _searchMatches.Count; index++)
        {
            var match = _searchMatches[index];
            var highlight = new Microsoft.UI.Xaml.Documents.TextHighlighter
            {
                Background = new Microsoft.UI.Xaml.Media.SolidColorBrush(index == _activeSearchMatch
                    ? Microsoft.UI.Colors.Orange : Microsoft.UI.Colors.PaleGoldenrod),
                Foreground = new Microsoft.UI.Xaml.Media.SolidColorBrush(Microsoft.UI.Colors.Black),
            };
            highlight.Ranges.Add(new Microsoft.UI.Xaml.Documents.TextRange { StartIndex = match.Start, Length = match.Length });
            _paragraphTexts[match.Block].TextHighlighters.Add(highlight);
        }
        SearchMatchCount.Text = string.IsNullOrWhiteSpace(TranscriptSearchBox.Text) ? ""
            : _searchMatches.Count == 0 ? "No matches" : $"{_activeSearchMatch + 1} / {_searchMatches.Count}";
        PreviousSearchMatch.IsEnabled = NextSearchMatch.IsEnabled = _searchMatches.Count > 0;
        if (_activeSearchMatch < 0) return;
        var active = _searchMatches[_activeSearchMatch];
        var target = _paragraphTexts[active.Block];
        target.UpdateLayout();
        var position = target.ContentStart.GetPositionAtOffset(active.Start, Microsoft.UI.Xaml.Documents.LogicalDirection.Forward);
        var options = new BringIntoViewOptions { VerticalAlignmentRatio = 0.35, AnimationDesired = false };
        if (position is not null) options.TargetRect = position.GetCharacterRect(Microsoft.UI.Xaml.Documents.LogicalDirection.Forward);
        target.StartBringIntoView(options);
    }

    private void MoveSearchMatch(int direction)
    {
        if (_searchMatches.Count == 0) return;
        _activeSearchMatch = (_activeSearchMatch + direction + _searchMatches.Count) % _searchMatches.Count;
        HighlightSearchMatches();
    }

    private void PreviousSearchMatch_Click(object sender, RoutedEventArgs e) => MoveSearchMatch(-1);
    private void NextSearchMatch_Click(object sender, RoutedEventArgs e) => MoveSearchMatch(1);

    private void FindTranscript_Invoked(Microsoft.UI.Xaml.Input.KeyboardAccelerator sender, Microsoft.UI.Xaml.Input.KeyboardAcceleratorInvokedEventArgs args)
    {
        if (Vm.SelectedItem is null) return;
        TranscriptSearchBox.Focus(FocusState.Keyboard);
        TranscriptSearchBox.SelectAll();
        args.Handled = true;
    }

    private void TranscriptSearch_KeyDown(object sender, Microsoft.UI.Xaml.Input.KeyRoutedEventArgs e)
    {
        if (e.Key == Windows.System.VirtualKey.Enter)
        {
            var shift = Microsoft.UI.Input.InputKeyboardSource.GetKeyStateForCurrentThread(Windows.System.VirtualKey.Shift)
                .HasFlag(Windows.UI.Core.CoreVirtualKeyStates.Down);
            MoveSearchMatch(shift ? -1 : 1);
            e.Handled = true;
        }
        else if (e.Key == Windows.System.VirtualKey.Escape)
        {
            TranscriptSearchBox.Text = string.Empty;
            e.Handled = true;
        }
    }

    private void ItemsList_DragItemsStarting(object sender, DragItemsStartingEventArgs e)
    {
        if (e.Items.FirstOrDefault() is TranscriptItemViewModel vm)
        {
            e.Data.SetText(vm.Id.ToString());
            e.Data.RequestedOperation = DataPackageOperation.Move;
        }
    }

    // MARK: - Detail pane

    private async void UpdateDetail(TranscriptItemViewModel? vm)
    {
        var detailVersion = ++_detailVersion;
        _editingTitleId = null;
        DetailTitleEditor.Visibility = Visibility.Collapsed;
        var hasSelection = vm is not null;
        LibraryPane.Visibility = hasSelection ? Visibility.Collapsed : Visibility.Visible;
        DocumentPane.Visibility = hasSelection ? Visibility.Visible : Visibility.Collapsed;
        RefreshDocumentLayout();
        _audioMediaPlayer.Pause();
        _audioMediaPlayer.Source = null;
        AudioPlayer.Visibility = Visibility.Collapsed;
        AudioHint.Text = "Loading audio…";
        _readableBlocks = [];
        TranscriptSearchBox.Text = string.Empty;
        RenderParagraphs();
        DetailBody.Text = string.Empty;
        EmptyDetail.Visibility = hasSelection ? Visibility.Collapsed : Visibility.Visible;
        DetailActions.Visibility = hasSelection ? Visibility.Visible : Visibility.Collapsed;
        DetailTitle.Visibility = DetailMeta.Visibility = DetailBody.Visibility =
            hasSelection ? Visibility.Visible : Visibility.Collapsed;

        if (vm is null)
        {
            AudioPlayer.Visibility = Visibility.Collapsed;
            _audioMediaPlayer.Pause();
            _audioMediaPlayer.Source = null;
            PlaybackError.IsOpen = false;
            DetailWarning.IsOpen = false;
            return;
        }

        DetailTitle.Text = vm.Title;
        TitleBreadcrumb.Text = vm.Title;
        MatterBreadcrumb.Content = vm.Matter;
        MatterTitle.Text = vm.Matter;
        DetailMeta.Text = $"{vm.Matter}  ·  {vm.Subtitle}  ·  Added {vm.Recorded}";
        RenderParticipants();
        SourceText.Text = $"Source: {vm.Item.SourceName ?? vm.Title}\nDuration: {vm.Duration}\nAdded: {vm.Recorded}";
        DetailWarning.IsOpen = vm.HasWarning;
        DetailWarning.Message = vm.Warning ?? string.Empty;

        // Transcript text preview (frontmatter stripped).
        try
        {
            var content = await File.ReadAllTextAsync(Vm.Store.TranscriptPath(vm.Item));
            if (detailVersion != _detailVersion) return;
            _readableBlocks = TranscriptReader.Parse(content);
            vm.Item.ParticipantRoles = TranscriptParticipants.Read(content);
            RenderParticipants();
            RenderParagraphs();
            DetailBody.Text = _readableBlocks.Count == 0 ? "This transcript contains no speech text." : string.Empty;
        }
        catch (Exception error)
        {
            if (detailVersion != _detailVersion) return;
            DetailBody.Text = "Could not load the transcript. Try reopening this recording.";
            DetailWarning.Message = error.Message;
            DetailWarning.IsOpen = true;
        }

        // Audio playback.
        _audioMediaPlayer.Pause();
        _audioMediaPlayer.Source = null;
        PlaybackError.IsOpen = false;
        var audioPath = Vm.Store.AudioPath(vm.Item);
        if (audioPath is not null && File.Exists(audioPath))
        {
            try
            {
                // Some Windows installations silently refuse AAC/M4A playback even though the
                // transport controls remain enabled. Decode once to PCM WAV with our bundled
                // ffmpeg so playback does not depend on an optional Windows codec.
                var playbackPath = await PreparePlaybackAudioAsync(audioPath, vm.Id);
                if (detailVersion != _detailVersion) return;
                var file = await StorageFile.GetFileFromPathAsync(playbackPath);
                if (detailVersion != _detailVersion) return;
                _audioMediaPlayer.IsMuted = false;
                _audioMediaPlayer.Volume = 1.0;
                _audioMediaPlayer.Source = MediaSource.CreateFromStorageFile(file);
                AudioPlayer.Visibility = Visibility.Visible;
                AudioHint.Text = "Select a timestamp to listen to the source recording";
                foreach (var button in _timestampButtons) button.IsEnabled = true;
            }
            catch (Exception error)
            {
                if (detailVersion != _detailVersion) return;
                ShowPlaybackError(error.Message);
            }
        }
        else
        {
            AudioPlayer.Visibility = Visibility.Collapsed;
            AudioHint.Text = "No audio attached · transcript available for reading";
        }
    }

    private async Task<string> PreparePlaybackAudioAsync(string sourcePath, Guid itemId)
    {
        if (Path.GetExtension(sourcePath).Equals(".wav", StringComparison.OrdinalIgnoreCase))
            return sourcePath;

        var sourceStamp = File.GetLastWriteTimeUtc(sourcePath).Ticks;
        var cacheDirectory = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Transcriber", "PlaybackCache");
        Directory.CreateDirectory(cacheDirectory);
        var wavPath = Path.Combine(cacheDirectory, $"{itemId:N}-{sourceStamp}.wav");
        if (File.Exists(wavPath)) return wavPath;

        await ProcessRunner.RunOrThrowAsync(
            _tools.FFmpeg,
            ["-hide_banner", "-loglevel", "error", "-nostdin", "-y", "-i", sourcePath,
             "-vn", "-ac", "2", "-ar", "48000", "-c:a", "pcm_s16le", wavPath],
            "ffmpeg");
        return wavPath;
    }

    private void AudioMediaPlayer_MediaFailed(MediaPlayer sender, MediaPlayerFailedEventArgs args)
    {
        DispatcherQueue.TryEnqueue(() =>
            ShowPlaybackError(string.IsNullOrWhiteSpace(args.ErrorMessage)
                ? args.ExtendedErrorCode?.Message ?? "Windows could not decode this recording."
                : args.ErrorMessage));
    }

    private void ShowPlaybackError(string message)
    {
        _audioMediaPlayer.Pause();
        AudioPlayer.Visibility = Visibility.Collapsed;
        PlaybackError.Message = message;
        PlaybackError.IsOpen = true;
        AudioHint.Text = "Audio unavailable";
        foreach (var button in _timestampButtons) button.IsEnabled = false;
    }

    /// <summary>Drops the leading <c>--- … ---</c> block for a readable preview.</summary>
    private static string StripFrontmatter(string content)
    {
        if (!content.StartsWith("---")) return content.Trim();
        var end = content.IndexOf("\n---", 3, StringComparison.Ordinal);
        return end < 0 ? content.Trim() : content[(end + 4)..].Trim();
    }

    // MARK: - Toolbar actions

    private async void RootGrid_Loaded(object sender, RoutedEventArgs e)
    {
        if (_onboardingShown || _settings.HasCompletedOnboarding) return;
        _onboardingShown = true;
        await ShowOnboardingAsync();
    }

    private async Task ShowOnboardingAsync()
    {
        var name = new TextBox
        {
            Header = "Your name",
            PlaceholderText = "Used for your microphone track in transcripts",
            Text = _settings.UserName,
        };
        var workArea = CreateWorkAreaSelector(_settings.WorkArea);
        var customVocabulary = new TextBox
        {
            Header = "Additional names or specialist terms (optional)",
            PlaceholderText = "Names, organisations, abbreviations…",
            Text = _settings.CustomVocabulary,
            TextWrapping = TextWrapping.Wrap,
            AcceptsReturn = true,
            MinHeight = 70,
        };
        var explanation = new TextBlock
        {
            Text = "These details stay on this computer. Your work area adds a small vocabulary hint to improve recognition; it does not restrict what can be transcribed.",
            TextWrapping = TextWrapping.Wrap,
        };
        var panel = new StackPanel { Spacing = 12, Width = 460 };
        panel.Children.Add(explanation);
        panel.Children.Add(name);
        panel.Children.Add(workArea);
        panel.Children.Add(customVocabulary);
        var dialog = new ContentDialog
        {
            XamlRoot = Content.XamlRoot,
            Title = "Set up Transcriber",
            Content = new ScrollViewer { Content = panel, MaxHeight = 520 },
            PrimaryButtonText = "Continue",
            DefaultButton = ContentDialogButton.Primary,
        };
        if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;
        _settings.UserName = name.Text.Trim();
        _settings.WorkArea = workArea.SelectedItem as string ?? "General";
        _settings.CustomVocabulary = customVocabulary.Text.Trim();
        _settings.HasCompletedOnboarding = true;
        _settings.Save();
    }

    private static ComboBox CreateWorkAreaSelector(string selected)
    {
        var selector = new ComboBox { Header = "Where do you work?", HorizontalAlignment = HorizontalAlignment.Stretch };
        foreach (var area in WorkAreaVocabulary.Areas) selector.Items.Add(area);
        selector.SelectedItem = WorkAreaVocabulary.Areas.Contains(selected) ? selected : "General";
        return selector;
    }

    private void OpenLogs_Click(object sender, RoutedEventArgs e)
    {
        var directory = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Transcriber", "Logs");
        Directory.CreateDirectory(directory);
        System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo("explorer.exe", directory)
        {
            UseShellExecute = true,
        });
    }

    private async void Settings_Click(object sender, RoutedEventArgs e)
    {
        var selector = new ComboBox
        {
            Header = "Recognition quality",
            HorizontalAlignment = HorizontalAlignment.Stretch,
            ItemsSource = TranscriptionModels.All,
            DisplayMemberPath = nameof(TranscriptionModelOption.Title),
            SelectedItem = TranscriptionModels.Get(_settings.Quality),
        };
        var title = new TextBlock { FontSize = 18, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold };
        var description = new TextBlock
        {
            TextWrapping = TextWrapping.Wrap,
            Foreground = new Microsoft.UI.Xaml.Media.SolidColorBrush(Microsoft.UI.Colors.Gray),
        };
        var availability = new TextBlock { TextWrapping = TextWrapping.Wrap };
        var panel = new StackPanel { Spacing = 8, Width = 440 };
        panel.Children.Add(title);
        panel.Children.Add(description);
        panel.Children.Add(selector);

        panel.Children.Add(availability);
        var reduceEcho = new ToggleSwitch
        {
            Header = "Reduce echo when using speakers",
            IsOn = _settings.ReduceSpeakerEcho,
            Margin = new Thickness(0, 8, 0, 0),
        };
        panel.Children.Add(reduceEcho);
        var userName = new TextBox
        {
            Header = "Your name in transcripts",
            PlaceholderText = "You",
            Text = _settings.UserName,
            Margin = new Thickness(0, 12, 0, 0),
        };
        var workArea = CreateWorkAreaSelector(_settings.WorkArea);
        var customVocabulary = new TextBox
        {
            Header = "Additional vocabulary",
            Text = _settings.CustomVocabulary,
            TextWrapping = TextWrapping.Wrap,
            AcceptsReturn = true,
            MinHeight = 60,
        };
        panel.Children.Add(userName);
        panel.Children.Add(workArea);
        panel.Children.Add(customVocabulary);
        var dialog = new ContentDialog
        {
            XamlRoot = Content.XamlRoot,
            Title = "Transcription quality",
            Content = new ScrollViewer { Content = panel, MaxHeight = 520 },
            PrimaryButtonText = "Save",
            CloseButtonText = "Cancel",
            DefaultButton = ContentDialogButton.Primary,
        };
        var logs = new Button { Content = "Open diagnostic logs" };
        logs.Click += OpenLogs_Click;
        panel.Children.Add(new Expander
        {
            Header = "Advanced processing details", HorizontalAlignment = HorizontalAlignment.Stretch,
            Content = logs,
        });
        void RefreshChoice()
        {
            var option = (TranscriptionModelOption)selector.SelectedItem;
            var modelPath = Path.Combine(AppContext.BaseDirectory, "models", option.FileName);
            title.Text = option.Title;
            description.Text = option.Description;
            var installed = File.Exists(modelPath);
            availability.Text = installed ? "Ready to transcribe on this device." : "Recognition files will be downloaded when you save.";
            dialog.PrimaryButtonText = installed ? "Save" : "Download & save";
        }
        selector.SelectionChanged += (_, _) => RefreshChoice();
        RefreshChoice();
        if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;

        var quality = ((TranscriptionModelOption)selector.SelectedItem).Quality;
        var selected = TranscriptionModels.Get(quality);
        var modelPath = Path.Combine(AppContext.BaseDirectory, "models", selected.FileName);
        if (!File.Exists(modelPath) && !await DownloadModelAsync(selected, modelPath)) return;

        _settings.Quality = quality;
        _settings.ReduceSpeakerEcho = reduceEcho.IsOn;
        _settings.UserName = userName.Text.Trim();
        _settings.WorkArea = workArea.SelectedItem as string ?? "General";
        _settings.CustomVocabulary = customVocabulary.Text.Trim();
        _settings.HasCompletedOnboarding = true;
        _settings.Save();
        _tools = ToolPaths.FromAppDirectory(AppContext.BaseDirectory, selected.FileName, VadFile);
        Vm.StatusMessage = $"Transcription quality: {selected.Title}.";
    }

    private async Task<bool> DownloadModelAsync(TranscriptionModelOption model, string destination)
    {
        using var cancellation = new CancellationTokenSource();
        _modelDownloadCancellation = cancellation;
        _modelDownloadCompletion = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var finished = false;
        var progressBar = new ProgressBar { Minimum = 0, Maximum = 100, Width = 420, IsIndeterminate = true };
        var progressText = new TextBlock
        {
            Text = $"Connecting to download {model.Title}…",
            TextWrapping = TextWrapping.Wrap,
        };
        var content = new StackPanel { Spacing = 10 };
        content.Children.Add(progressText);
        content.Children.Add(progressBar);
        var dialog = new ContentDialog
        {
            XamlRoot = Content.XamlRoot,
            Title = "Downloading transcription model",
            Content = content,
            CloseButtonText = "Cancel",
        };
        dialog.Closing += (_, args) =>
        {
            if (finished) return;
            args.Cancel = true;
            cancellation.Cancel();
            dialog.IsEnabled = false;
            progressText.Text = "Cancelling download…";
        };
        var dialogOperation = dialog.ShowAsync();
        var progress = new Progress<ModelDownloadProgress>(value =>
        {
            if (finished || cancellation.IsCancellationRequested) return;
            progressBar.IsIndeterminate = value.Stage is ModelDownloadStage.Connecting or ModelDownloadStage.Verifying;
            progressBar.Value = value.Percent;
            progressText.Text = value.Stage switch
            {
                ModelDownloadStage.Connecting => $"Connecting to download {model.Title}…",
                ModelDownloadStage.Verifying => "Download complete. Checking the model file…",
                ModelDownloadStage.Complete => "Model verified and ready.",
                _ => $"Downloading {model.Title}… {value.Percent:0}% · {value.Received / 1048576d:0} / {value.Total / 1048576d:0} MB",
            };
        });

        try
        {
            await ModelDownloads.DownloadAsync(model.DownloadUrl, destination, model.DownloadBytes, model.Sha256, progress, cancellation.Token);
            finished = true;
            dialog.Hide();
            await dialogOperation;
            Vm.StatusMessage = $"{model.Title} model downloaded and verified.";
            return true;
        }
        catch (OperationCanceledException)
        {
            finished = true;
            dialog.Hide();
            await dialogOperation;
            Vm.StatusMessage = "Model download cancelled.";
            return false;
        }
        catch (Exception ex)
        {
            finished = true;
            dialog.Hide();
            await dialogOperation;
            var error = new ContentDialog
            {
                XamlRoot = Content.XamlRoot,
                Title = "Model download failed",
                Content = ex.Message,
                CloseButtonText = "OK",
            };
            await error.ShowAsync();
            return false;
        }
        finally
        {
            _modelDownloadCancellation = null;
            _modelDownloadCompletion.TrySetResult();
        }
    }

    private void StartRecording_Click(object sender, RoutedEventArgs e)
    {
        if (_recording is not null || Vm.IsBusy) return;
        try
        {
            var root = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "Transcriber", "Recordings");
            var session = new RecordingSession(root);
            session.Updated += Recording_Updated;
            session.Faulted += Recording_Faulted;
            session.Start(captureSystemAudio: true);
            _recording = session;
            Vm.StatusMessage = null;
            IdleRecordingControls.Visibility = Visibility.Collapsed;
            ActiveRecordingControls.Visibility = Visibility.Visible;
            RecordingSource.Text = session.HasSystemAudio
                ? $"Mic: {session.MicDeviceName}  •  System: {session.SystemDeviceName}"
                : $"Mic: {session.MicDeviceName}  •  System audio unavailable";
            RecordingWarningText.Text = string.Empty;
            _recordingTimer.Start();
            RefreshRecordingUi();
        }
        catch (Exception error)
        {
            _recording?.Dispose();
            _recording = null;
            Vm.StatusMessage = "Could not start recording: " + error.Message;
        }
    }

    private void PauseRecording_Click(object sender, RoutedEventArgs e)
    {
        if (_recording is not { } recording) return;
        if (recording.State == RecordingState.Paused) recording.Resume();
        else recording.Pause();
        RefreshRecordingUi();
    }

    private async void StopRecording_Click(object sender, RoutedEventArgs e)
    {
        if (_recording is not { } recording) return;
        SetRecordingButtonsEnabled(false);
        RecordingSource.Text = "Saving recording…";
        RecordingWarningText.Text = "This can take a moment for a long meeting.";
        try
        {
            // Ask about the speakers right away, while the recording is still being saved, so
            // the question doesn't pop up minutes later. Unanswered → auto-detect.
            var finalizing = recording.StopAndFinalizeAsync(_tools.FFmpeg);
            var expectedSpeakers = await PromptForSpeakerCountAsync(
                allowCancel: false, autoDetectAfter: SpeakerPromptTimeout, dismissWhenFaulted: finalizing);
            var result = await finalizing;
            RecordingSource.Text = "Transcribing recording…";
            RecordingWarningText.Text = result.Warning ?? string.Empty;
            await Vm.ImportAsync(
                result.FinalPath,
                _tools,
                language: "auto",
                vocabulary: _settings.Vocabulary,
                recordingWarning: result.Warning,
                tracks: result.SourceTracks.Select(Path.GetFileName).OfType<string>().ToList(),
                expectedSpeakers: expectedSpeakers ?? -1,
                localSpeakerName: _settings.UserName, reduceSpeakerEcho: _settings.ReduceSpeakerEcho);
            Vm.SelectedItem = Vm.Items.FirstOrDefault();
            ItemsList.SelectedItem = Vm.SelectedItem;
        }
        catch (Exception error)
        {
            Vm.StatusMessage = "Could not save recording: " + error.Message;
        }
        finally
        {
            recording.Updated -= Recording_Updated;
            recording.Faulted -= Recording_Faulted;
            recording.Dispose();
            _recording = null;
            SetIdleRecordingUi();
        }
    }

    private async void DiscardRecording_Click(object sender, RoutedEventArgs e)
    {
        if (_recording is not { } recording) return;
        var dialog = new ContentDialog
        {
            XamlRoot = Content.XamlRoot,
            Title = "Discard this recording?",
            Content = "The microphone and system-audio tracks from this recording will be deleted.",
            PrimaryButtonText = "Discard",
            CloseButtonText = "Keep recording",
            DefaultButton = ContentDialogButton.Close,
        };
        if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;

        SetRecordingButtonsEnabled(false);
        try { await recording.DiscardAsync(); }
        finally
        {
            recording.Dispose();
            _recording = null;
            Vm.StatusMessage = "Recording discarded.";
            SetIdleRecordingUi();
        }
    }

    private void Recording_Updated(object? sender, EventArgs e) =>
        DispatcherQueue.TryEnqueue(RefreshRecordingUi);

    private void Recording_Faulted(object? sender, string message) =>
        DispatcherQueue.TryEnqueue(() => RecordingWarningText.Text = "Capture error: " + message);

    private void RefreshRecordingUi()
    {
        if (_recording is not { } recording) return;
        RecordingTime.Text = FormatElapsed(recording.Elapsed);
        if (!_meterTimer.IsEnabled)
        {
            _lastMeterTick = System.Diagnostics.Stopwatch.GetTimestamp();
            _meterTimer.Start();
        }
        var paused = recording.State == RecordingState.Paused;
        PauseRecordingButton.Content = paused ? "Resume" : "Pause";
        RecordingDot.Foreground = new Microsoft.UI.Xaml.Media.SolidColorBrush(
            paused ? Microsoft.UI.Colors.Orange : Microsoft.UI.Colors.Red);
        var warning = recording.HealthWarning(DateTimeOffset.UtcNow);
        if (warning is not null) RecordingWarningText.Text = warning;
    }

    private void RefreshMicrophoneMeter()
    {
        var now = System.Diagnostics.Stopwatch.GetTimestamp();
        var seconds = System.Diagnostics.Stopwatch.GetElapsedTime(_lastMeterTick, now).TotalSeconds;
        _lastMeterTick = now;
        var target = _recording is { State: RecordingState.Recording } recording
            && recording.HealthWarning(DateTimeOffset.UtcNow) is null ? recording.MicLevel * 100 : 0;
        // Time-based attack/release stays consistent across timer delays.
        var timeConstant = target > MicLevel.Value ? 0.09 : 0.35;
        var next = MicLevel.Value + (target - MicLevel.Value) * (1 - Math.Exp(-seconds / timeConstant));
        MicLevel.Value = next < 0.1 ? 0 : next;
    }

    private void SetRecordingButtonsEnabled(bool enabled)
    {
        PauseRecordingButton.IsEnabled = enabled;
        DiscardRecordingButton.IsEnabled = enabled;
        StopRecordingButton.IsEnabled = enabled;
    }

    private void SetIdleRecordingUi()
    {
        _recordingTimer.Stop();
        _meterTimer.Stop();
        ActiveRecordingControls.Visibility = Visibility.Collapsed;
        IdleRecordingControls.Visibility = Visibility.Visible;
        SetRecordingButtonsEnabled(true);
        MicLevel.Value = 0;
    }

    private static string FormatElapsed(TimeSpan elapsed) => elapsed.TotalHours >= 1
        ? elapsed.ToString(@"h\:mm\:ss")
        : elapsed.ToString(@"mm\:ss");

    private async void Import_Click(object sender, RoutedEventArgs e)
    {
        if (Vm.IsBusy) return;
        var picker = new FileOpenPicker { ViewMode = PickerViewMode.List };
        foreach (var ext in new[] { ".m4a", ".mp3", ".ogg", ".opus", ".wav", ".flac", ".mp4", ".mov", ".mkv", ".webm" })
        {
            picker.FileTypeFilter.Add(ext);
        }
        InitializeWithWindow(picker);
        var file = await picker.PickSingleFileAsync();
        if (file is null) return;
        await ImportFileAsync(file.Path);
    }

    private async void ImportTranscript_Click(object sender, RoutedEventArgs e)
    {
        if (Vm.IsBusy || _recording is not null) return;
        try
        {
            var picker = new FileOpenPicker { ViewMode = PickerViewMode.List };
            picker.FileTypeFilter.Add(".md");
            InitializeWithWindow(picker);
            var file = await picker.PickSingleFileAsync();
            if (file is not null) await ImportSavedTranscriptAsync(file.Path);
        }
        catch (Exception ex) { Vm.StatusMessage = $"Import failed: {ex.Message}"; }
    }

    private async Task ImportSavedTranscriptAsync(string transcriptPath, string? audioPath = null)
    {
        if (Vm.IsBusy || _recording is not null) return;
        var importing = false;
        try
        {
            if (audioPath is null)
            {
                var dialog = new ContentDialog
                {
                    XamlRoot = RootGrid.XamlRoot,
                    Title = "Import saved transcript",
                    Content = "Add the original recording to listen and jump to timestamps. The transcript will be imported without transcribing it again.",
                    PrimaryButtonText = "Choose recording",
                    SecondaryButtonText = "Transcript only",
                    CloseButtonText = "Cancel",
                };
                var choice = await dialog.ShowAsync();
                if (choice == ContentDialogResult.None) return;
                if (choice == ContentDialogResult.Primary)
                {
                    var picker = new FileOpenPicker { ViewMode = PickerViewMode.List };
                    foreach (var extension in MediaExtensions) picker.FileTypeFilter.Add(extension);
                    InitializeWithWindow(picker);
                    var audio = await picker.PickSingleFileAsync();
                    if (audio is null) return;
                    audioPath = audio.Path;
                }
            }
            if (Vm.IsBusy || _recording is not null) return;
            Vm.IsBusy = true;
            importing = true;
            Vm.ProcessingDetail = "Importing saved transcript…";
            Vm.ProcessingProgress = 0;
            var projectId = Vm.Selection.Kind == LibrarySelectionKind.Project ? Vm.Selection.ProjectId : null;
            var item = Vm.Store.ImportTranscript(transcriptPath, audioPath, projectId);
            Vm.SearchQuery = string.Empty;
            Vm.ReloadItems();
            ItemsList.SelectedItem = Vm.Items.FirstOrDefault(candidate => candidate.Id == item.Id);
            Vm.StatusMessage = audioPath is null ? "Transcript imported." : "Transcript and recording imported.";
        }
        catch (Exception ex) { Vm.StatusMessage = $"Import failed: {ex.Message}"; }
        finally { if (importing) Vm.IsBusy = false; }
    }

    private void Window_DragOver(object sender, DragEventArgs e)
    {
        if (!Vm.IsBusy && e.DataView.Contains(StandardDataFormats.StorageItems))
        {
            e.AcceptedOperation = DataPackageOperation.Copy;
            e.DragUIOverride.Caption = "Import recording or transcript with its audio";
        }
    }

    private async void Window_Drop(object sender, DragEventArgs e)
    {
        if (Vm.IsBusy || !e.DataView.Contains(StandardDataFormats.StorageItems)) return;
        var files = (await e.DataView.GetStorageItemsAsync()).OfType<StorageFile>().ToList();
        var transcripts = files.Where(file => string.Equals(file.FileType, ".md", StringComparison.OrdinalIgnoreCase)).ToList();
        if (transcripts.Count == 1 && (files.Count == 1 ||
            (files.Count == 2 && files.Any(file => IsSupportedMedia(file.Path)))))
        {
            await ImportSavedTranscriptAsync(transcripts[0].Path, files.FirstOrDefault(file => IsSupportedMedia(file.Path))?.Path);
            return;
        }
        if (files.Count != 1 || !IsSupportedMedia(files[0].Path))
        {
            Vm.StatusMessage = "Drop one recording, or one .md transcript together with its recording.";
            return;
        }
        await ImportFileAsync(files[0].Path);
    }

    private async Task ImportFileAsync(string path)
    {
        if (Vm.IsBusy || !IsSupportedMedia(path)) return;
        var expectedSpeakers = await PromptForSpeakerCountAsync();
        if (expectedSpeakers is null) return;
        await Vm.ImportAsync(path, _tools, language: "auto", vocabulary: _settings.Vocabulary,
            expectedSpeakers: expectedSpeakers.Value, localSpeakerName: _settings.UserName,
            reduceSpeakerEcho: _settings.ReduceSpeakerEcho);
    }

    private static readonly string[] MediaExtensions =
    {
        ".m4a", ".mp3", ".ogg", ".opus", ".wav", ".flac", ".mp4", ".mov", ".mkv", ".webm",
    };

    private static bool IsSupportedMedia(string path) =>
        MediaExtensions.Contains(Path.GetExtension(path), StringComparer.OrdinalIgnoreCase);

    private void CancelProcessing_Click(object sender, RoutedEventArgs e)
    {
        Vm.CancelProcessing();
    }

    private async void NewProject_Click(object sender, RoutedEventArgs e)
    {
        var name = await PromptForTextAsync("New project", "Project name", "");
        if (!string.IsNullOrWhiteSpace(name)) Vm.CreateProject(name!.Trim());
    }

    // MARK: - Item context actions

    private TranscriptItemViewModel? ItemOf(object sender) =>
        (sender as FrameworkElement)?.DataContext as TranscriptItemViewModel ?? Vm.SelectedItem;

    private void RevealInExplorer_Click(object sender, RoutedEventArgs e)
    {
        if (ItemOf(sender) is not { } vm) return;
        var path = Vm.Store.TranscriptPath(vm.Item);
        System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo
        {
            FileName = "explorer.exe",
            Arguments = $"/select,\"{path}\"",
            UseShellExecute = true,
        });
    }

    private void RevealSourceTracks_Click(object sender, RoutedEventArgs e)
    {
        if (ItemOf(sender) is not { } vm) return;
        var folder = Vm.Store.SourceTracksFolder(vm.Item);
        if (!Directory.Exists(folder))
        {
            Vm.StatusMessage = "This library item has no retained source tracks. Older recordings may still have them in the Recordings folder.";
            return;
        }
        System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo
        {
            FileName = "explorer.exe", Arguments = $"\"{folder}\"", UseShellExecute = true,
        });
    }

    private async void CopyTranscript_Click(object sender, RoutedEventArgs e)
    {
        if (ItemOf(sender) is not { } vm) return;
        try
        {
            var content = await File.ReadAllTextAsync(Vm.Store.TranscriptPath(vm.Item));
            var package = new DataPackage();
            package.SetText(StripFrontmatter(content));
            Clipboard.SetContent(package);
            Clipboard.Flush();
            Vm.StatusMessage = "Transcript copied.";
        }
        catch (Exception ex)
        {
            Vm.StatusMessage = $"Could not copy transcript: {ex.Message}";
        }
    }

    private async void Open_Click(object sender, RoutedEventArgs e)
    {
        if (ItemOf(sender) is not { } vm) return;
        var file = await StorageFile.GetFileFromPathAsync(Vm.Store.TranscriptPath(vm.Item));
        await Windows.System.Launcher.LaunchFileAsync(file);
    }

    private void ExportTranscriptDownloads_Click(object sender, RoutedEventArgs e) =>
        ExportToDownloads(ItemOf(sender), ExportKind.Transcript);

    private void ExportAudioDownloads_Click(object sender, RoutedEventArgs e) =>
        ExportToDownloads(ItemOf(sender), ExportKind.Audio);

    private async void ExportTranscriptAs_Click(object sender, RoutedEventArgs e) =>
        await ExportWithPickerAsync(ItemOf(sender), ExportKind.Transcript);

    private void ExportToDownloads(TranscriptItemViewModel? vm, ExportKind kind)
    {
        if (vm is null) return;
        try
        {
            var downloads = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Downloads");
            var destination = Path.Combine(downloads, Vm.ExportName(vm, kind));
            Vm.Export(vm.Id, kind, destination);
            Vm.StatusMessage = $"Saved to {destination}";
        }
        catch (Exception ex)
        {
            Vm.StatusMessage = $"Export failed: {ex.Message}";
        }
    }

    private async Task ExportWithPickerAsync(TranscriptItemViewModel? vm, ExportKind kind)
    {
        if (vm is null) return;
        var picker = new FileSavePicker { SuggestedFileName = Path.GetFileNameWithoutExtension(Vm.ExportName(vm, kind)) };
        var ext = Path.GetExtension(Vm.ExportName(vm, kind));
        picker.FileTypeChoices.Add(kind == ExportKind.Transcript ? "Markdown" : "Audio", [ext]);
        InitializeWithWindow(picker);
        var file = await picker.PickSaveFileAsync();
        if (file is null) return;
        try { Vm.Export(vm.Id, kind, file.Path); Vm.StatusMessage = $"Saved to {file.Path}"; }
        catch (Exception ex) { Vm.StatusMessage = $"Export failed: {ex.Message}"; }
    }

    private void DetailTitle_DoubleTapped(object sender, Microsoft.UI.Xaml.Input.DoubleTappedRoutedEventArgs e)
    {
        if (Vm.SelectedItem is not { } item) return;
        _editingTitleId = item.Id;
        DetailTitleEditor.Text = item.Title;
        DetailTitle.Visibility = Visibility.Collapsed;
        DetailTitleEditor.Visibility = Visibility.Visible;
        DetailTitleEditor.Focus(FocusState.Programmatic);
        DetailTitleEditor.SelectAll();
        e.Handled = true;
    }

    private void DetailTitleEditor_KeyDown(object sender, Microsoft.UI.Xaml.Input.KeyRoutedEventArgs e)
    {
        if (e.Key is not (Windows.System.VirtualKey.Enter or Windows.System.VirtualKey.Escape)) return;
        e.Handled = true;
        FinishTitleEdit(e.Key == Windows.System.VirtualKey.Enter);
    }

    private void DetailTitleEditor_LostFocus(object sender, RoutedEventArgs e) => FinishTitleEdit(true);

    private void FinishTitleEdit(bool save)
    {
        if (_editingTitleId is not { } id) return;
        _editingTitleId = null; // Collapsing the editor can raise LostFocus again.
        var title = DetailTitleEditor.Text.Trim();
        DetailTitleEditor.Visibility = Visibility.Collapsed;
        DetailTitle.Visibility = Visibility.Visible;
        if (!save || string.IsNullOrWhiteSpace(title) || Vm.SelectedItem?.Id != id || title == Vm.SelectedItem.Title) return;
        try
        {
            Vm.RenameItem(id, title);
            UpdateDetail(Vm.SelectedItem);
        }
        catch (Exception error)
        {
            Vm.StatusMessage = "Could not rename recording: " + error.Message;
        }
    }

    private async void Rename_Click(object sender, RoutedEventArgs e)
    {
        if (ItemOf(sender) is not { } vm) return;
        var name = await PromptForTextAsync("Rename", "Title", vm.Title);
        if (!string.IsNullOrWhiteSpace(name)) { Vm.RenameItem(vm.Id, name!.Trim()); UpdateDetail(Vm.SelectedItem); }
    }

    private async void RenameSpeakers_Click(object sender, RoutedEventArgs e)
    {
        if (ItemOf(sender) is not { } vm) return;
        var speakers = vm.Item.Speakers.Concat(vm.Id == Vm.SelectedItem?.Id
            ? _readableBlocks.Select(block => block.Speaker) : [])
            .Where(speaker => speaker.Length > 0).Distinct().ToList();
        if (speakers.Count == 0) { Vm.StatusMessage = "This transcript has no named participants to edit."; return; }
        var inputs = speakers.Select(speaker => new TextBox
        {
            Header = speaker,
            Text = speaker,
            PlaceholderText = "Speaker name",
        }).ToList();
        var roles = speakers.Select(speaker => new ComboBox
        {
            Header = "Role", ItemsSource = new[] { "Not specified", "Counsel", "Client" },
            SelectedItem = vm.Item.ParticipantRoles.GetValueOrDefault(speaker) ?? "Not specified",
            HorizontalAlignment = HorizontalAlignment.Stretch,
        }).ToList();
        var form = new StackPanel { Spacing = 10 };
        for (var index = 0; index < inputs.Count; index++)
        {
            form.Children.Add(inputs[index]);
            form.Children.Add(roles[index]);
        }
        var validation = new TextBlock { TextWrapping = TextWrapping.Wrap };
        form.Children.Add(validation);
        var dialog = new ContentDialog
        {
            XamlRoot = Content.XamlRoot,
            Title = "Edit participants",
            Content = new ScrollViewer { Content = form, MaxHeight = 440 },
            PrimaryButtonText = "Save",
            CloseButtonText = "Cancel",
            DefaultButton = ContentDialogButton.Primary,
        };
        dialog.PrimaryButtonClick += (_, args) =>
        {
            var names = inputs.Select(input => input.Text.Trim()).ToList();
            if (names.Any(name => name.Length == 0 || name.Contains('\n') || name.Contains('\r')) ||
                names.Distinct(StringComparer.OrdinalIgnoreCase).Count() != names.Count)
            {
                validation.Text = "Give each participant a different, non-empty name.";
                args.Cancel = true;
            }
        };
        if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;
        try
        {
            Vm.RenameSpeakers(vm.Id, speakers
                .Select((speaker, index) => (speaker, inputs[index].Text))
                .ToDictionary(pair => pair.speaker, pair => pair.Text));
            Vm.Store.SetParticipantRoles(vm.Id, inputs.Select((input, index) =>
                (Name: input.Text.Trim(), Role: roles[index].SelectedItem as string ?? "Not specified"))
                .ToDictionary(pair => pair.Name, pair => pair.Role));
            Vm.ReloadItems();
            ItemsList.SelectedItem = Vm.Items.FirstOrDefault(item => item.Id == vm.Id);
            UpdateDetail(Vm.SelectedItem);
        }
        catch (Exception error) { Vm.StatusMessage = $"Could not save participants: {error.Message}"; }
    }

    private async void Delete_Click(object sender, RoutedEventArgs e)
    {
        if (ItemOf(sender) is not { } vm) return;
        var dialog = new ContentDialog
        {
            XamlRoot = Content.XamlRoot,
            Title = "Delete permanently?",
            Content = $"“{vm.Title}” and its audio copy will be removed. Your original file is not affected.",
            PrimaryButtonText = "Delete",
            CloseButtonText = "Cancel",
            DefaultButton = ContentDialogButton.Close,
        };
        if (await dialog.ShowAsync() == ContentDialogResult.Primary)
        {
            Vm.DeleteItem(vm.Id);
            UpdateDetail(Vm.SelectedItem);
        }
    }

    // MARK: - Helpers

    private async Task<string?> PromptForTextAsync(string title, string placeholder, string initial)
    {
        var input = new TextBox { PlaceholderText = placeholder, Text = initial };
        var dialog = new ContentDialog
        {
            XamlRoot = Content.XamlRoot,
            Title = title,
            Content = input,
            PrimaryButtonText = "OK",
            CloseButtonText = "Cancel",
            DefaultButton = ContentDialogButton.Primary,
        };
        return await dialog.ShowAsync() == ContentDialogResult.Primary ? input.Text : null;
    }

    private static readonly TimeSpan SpeakerPromptTimeout = TimeSpan.FromSeconds(30);

    /// <summary>
    /// Asks how many people speak. With <paramref name="autoDetectAfter"/> the dialog counts down and
    /// answers "auto-detect" by itself unless the user touches the selector first; a fault of
    /// <paramref name="dismissWhenFaulted"/> closes it so the error isn't hidden behind the question.
    /// Returns null only when the user cancels.
    /// </summary>
    private async Task<int?> PromptForSpeakerCountAsync(
        bool allowCancel = true, TimeSpan? autoDetectAfter = null, Task? dismissWhenFaulted = null)
    {
        const int AutoDetect = -1;
        var selector = new ComboBox { Header = "How many people are speaking?" };
        foreach (var option in new[]
        {
            ("Auto-detect (experimental)", AutoDetect), ("2 speakers", 2), ("3 speakers", 3),
            ("4 speakers", 4), ("5 speakers", 5), ("6 speakers", 6),
        })
            selector.Items.Add(new ComboBoxItem { Content = option.Item1, Tag = option.Item2 });
        // With a countdown the preselected option is what a timeout picks, so show auto-detect.
        selector.SelectedIndex = autoDetectAfter is null ? 1 : 0;
        var explanation = new TextBlock
        {
            Text = "Choosing the count is more reliable for compressed meeting recordings.",
            TextWrapping = TextWrapping.Wrap,
        };
        var countdown = new TextBlock { TextWrapping = TextWrapping.Wrap, Opacity = 0.7 };
        var content = new StackPanel { Spacing = 10 };
        content.Children.Add(explanation);
        content.Children.Add(selector);
        var dialog = new ContentDialog
        {
            XamlRoot = Content.XamlRoot,
            Title = "Speaker detection",
            Content = content,
            PrimaryButtonText = "Transcribe",
            CloseButtonText = allowCancel ? "Cancel" : string.Empty,
            DefaultButton = ContentDialogButton.Primary,
        };

        var timedOut = false;
        var dismissed = false;
        DispatcherTimer? timer = null;
        if (autoDetectAfter is { } timeout)
        {
            var deadline = DateTime.UtcNow + timeout;
            void UpdateCountdown()
            {
                var left = Math.Max(0, (int)Math.Ceiling((deadline - DateTime.UtcNow).TotalSeconds));
                countdown.Text = $"Auto-detect will be used in {left} s if you don't choose.";
                if (left > 0) return;
                timer?.Stop();
                timedOut = true;
                dialog.Hide();
            }
            content.Children.Add(countdown);
            timer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(250) };
            timer.Tick += (_, _) => UpdateCountdown();
            // Any interaction with the selector means the user is choosing: stop the countdown.
            void StopCountdown()
            {
                if (timer is null || !timer.IsEnabled) return;
                timer.Stop();
                content.Children.Remove(countdown);
            }
            selector.DropDownOpened += (_, _) => StopCountdown();
            selector.SelectionChanged += (_, args) => { if (args.RemovedItems.Count > 0) StopCountdown(); };
            UpdateCountdown();
            timer.Start();
        }
        if (dismissWhenFaulted is not null)
        {
            _ = dismissWhenFaulted.ContinueWith(
                _ => DispatcherQueue.TryEnqueue(() => { dismissed = true; dialog.Hide(); }),
                CancellationToken.None, TaskContinuationOptions.NotOnRanToCompletion,
                TaskScheduler.Default);
        }

        ContentDialogResult answer;
        try { answer = await dialog.ShowAsync(); }
        finally { timer?.Stop(); }
        if (timedOut || dismissed) return AutoDetect;
        if (answer != ContentDialogResult.Primary) return allowCancel ? null : AutoDetect;
        return selector.SelectedItem is ComboBoxItem item && item.Tag is int count ? count : AutoDetect;
    }

    /// <summary>Unpackaged pickers/dialogs need the owning window handle.</summary>
    private void InitializeWithWindow(object target)
    {
        var hwnd = WinRT.Interop.WindowNative.GetWindowHandle(this);
        WinRT.Interop.InitializeWithWindow.Initialize(target, hwnd);
    }
}
