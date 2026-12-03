using System.Net;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Osmium.App.Services;
using Osmium.Core.Network;
using Windows.System;

namespace Osmium.App.Views;

/// <summary>
/// LAN direct section of the connect page: discovery list, manual IP entry
/// and LAN connect. LAN needs no account login, unlike the cloud path.
/// </summary>
public sealed partial class RemoteConnectPage : Page
{
    private LanAnnouncement? _selectedLanDevice;
    private bool _lanDiscoverySubscribed;

    private void StartLanDiscovery()
    {
        var discovery = App.Engine.LanDiscovery;
        if (!_lanDiscoverySubscribed)
        {
            discovery.PeerFound += _ => DispatcherQueue.TryEnqueue(RefreshLanDevicesList);
            discovery.PeerLost += _ => DispatcherQueue.TryEnqueue(RefreshLanDevicesList);
            _lanDiscoverySubscribed = true;
        }

        RefreshLanLocalAddress();
        RefreshLanDevicesList();
        _ = discovery.RefreshAsync(TimeSpan.FromSeconds(3));
    }

    private void RefreshLanLocalAddress()
    {
        var s = App.Engine.SettingsService.Settings;
        var ips = LanNetwork.GetLocalLanAddresses();
        LanLocalAddressText.Text = ips.Count == 0
            ? LocalizationService.GetString("Lan_NoLocalAddress")
            : LocalizationService.Format("Lan_LocalAddressFmt",
                string.Join(", ", ips.Select(ip => $"{ip}:{s.LanPort}")));
    }

    private void RefreshLanDevicesList()
    {
        bool enabled = App.Engine.SettingsService.Settings.LanEnabled;
        var peers = enabled
            ? App.Engine.LanDiscovery.Peers.Where(p => p.AllowRemote).ToList()
            : new List<LanAnnouncement>();
        LanDevicesList.ItemsSource = peers;
        LanDevicesList.Visibility = peers.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        LanNoDevicesText.Visibility = peers.Count > 0 ? Visibility.Collapsed : Visibility.Visible;
        LanNoDevicesText.Text =
            LocalizationService.GetString(enabled ? "Lan_NoDevices" : "Lan_DisabledHint");

        if (_selectedLanDevice != null && peers.All(p => p.DeviceId != _selectedLanDevice.DeviceId))
        {
            _selectedLanDevice = null;
            LanDevicesList.SelectedItem = null;
        }

        UpdateLanConnectButtonState();
    }

    private void UpdateLanConnectButtonState()
    {
        LanConnectButton.IsEnabled = !_isConnecting && !App.Engine.Coordinator.IsHostStreaming;
    }

    private void LanDevicesList_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (LanDevicesList.SelectedItem is LanAnnouncement ann)
        {
            _selectedLanDevice = ann;
            var local = LanNetwork.GetLocalLanAddresses();
            string address = ann.BestAddress(local) ?? ann.IpAddresses.FirstOrDefault() ?? string.Empty;
            if (!string.IsNullOrEmpty(address))
            {
                LanManualAddressBox.Text = $"{address}:{ann.Port}";
            }

            LanManualAccessCodeBox.Focus(FocusState.Programmatic);
        }
    }

    private async void LanRefreshButton_Click(object sender, RoutedEventArgs e)
    {
        await App.Engine.LanDiscovery.RefreshAsync(TimeSpan.FromSeconds(3));
        RefreshLanDevicesList();
    }

    private void LanManualAddressBox_KeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.Enter && !_isConnecting)
        {
            _ = StartLanConnectAsync();
        }
    }

    private void LanConnectButton_Click(object sender, RoutedEventArgs e)
        => _ = StartLanConnectAsync();

    private async Task StartLanConnectAsync()
    {
        if (_isConnecting || App.Engine.Coordinator.IsHostStreaming)
        {
            UpdateLanConnectButtonState();
            return;
        }

        if (!LanNetwork.TryParseLanEndpoint(LanManualAddressBox.Text, out IPAddress address, out int port))
        {
            await ShowErrorDialogAsync(LocalizationService.GetString("Lan_InvalidAddress"));
            return;
        }

        string code = LanManualAccessCodeBox.Password;
        if (string.IsNullOrWhiteSpace(code))
        {
            await ShowErrorDialogAsync(LocalizationService.GetString("Conn_EmptyCode"));
            return;
        }

        string? deviceId = null;
        if (_selectedLanDevice != null)
        {
            var local = LanNetwork.GetLocalLanAddresses();
            string? best = _selectedLanDevice.BestAddress(local);
            if (best != null && IPAddress.TryParse(best, out var bestIp) &&
                bestIp.Equals(address) && _selectedLanDevice.Port == port)
            {
                deviceId = _selectedLanDevice.DeviceId;
            }
        }

        _isConnecting = true;
        LanConnectButton.IsEnabled = false;
        ConnectButton.IsEnabled = false;

        using var cts = new CancellationTokenSource();
        try
        {
            var connectTask = App.Engine.Coordinator.ConnectToLanHostAsync(
                address,
                port,
                code,
                deviceId,
                viewOnly: false,
                ct: cts.Token);

            if (connectTask.IsCompleted)
            {
                var (okImmediate, msgImmediate) = await connectTask;
                RefreshRecentSessions();
                if (!okImmediate)
                {
                    await ShowErrorDialogAsync(msgImmediate);
                }

                return;
            }

            var targetLabel = new TextBlock
            {
                Text = LocalizationService.Format("Lan_TargetLabel", $"{address}:{port}"),
                FontSize = 12,
                Opacity = 0.72,
                TextWrapping = TextWrapping.Wrap
            };

            var progressRing = new ProgressRing
            {
                IsActive = true,
                Width = 22,
                Height = 22,
                VerticalAlignment = VerticalAlignment.Center
            };

            var stageText = new TextBlock
            {
                Text = LocalizationService.GetString("Assist_Connecting"),
                FontSize = 13,
                TextWrapping = TextWrapping.Wrap,
                HorizontalAlignment = HorizontalAlignment.Stretch,
                VerticalAlignment = VerticalAlignment.Center
            };

            var stageScroll = new ScrollViewer
            {
                MaxHeight = 260,
                HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
                VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
                VerticalAlignment = VerticalAlignment.Center,
                Content = stageText
            };

            var statusRow = new Grid
            {
                ColumnSpacing = 12
            };
            statusRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            statusRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            Grid.SetColumn(progressRing, 0);
            Grid.SetColumn(stageScroll, 1);
            statusRow.Children.Add(progressRing);
            statusRow.Children.Add(stageScroll);

            var bodyPanel = new StackPanel
            {
                Spacing = 12,
                MinWidth = 320,
                MaxWidth = 420
            };
            bodyPanel.Children.Add(targetLabel);
            bodyPanel.Children.Add(statusRow);

            var dlg = new ContentDialog
            {
                XamlRoot = XamlRoot,
                RequestedTheme = ActualTheme,
                Title = LocalizationService.GetString("Assist_ConnectingTitle"),
                Content = bodyPanel,
                CloseButtonText = LocalizationService.GetString("Assist_CancelBtn"),
                DefaultButton = ContentDialogButton.Close
            };

            bool userCanceled = false;
            bool closedForStream = false;
            bool switchedToError = false;

            _activeStageSink = stage =>
            {
                if (!switchedToError && !closedForStream)
                {
                    stageText.Text = stage;
                }
            };

            _activeStreamStartedSink = () =>
            {
                if (!closedForStream && !switchedToError)
                {
                    closedForStream = true;
                    dlg.Hide();
                }
            };

            dlg.Closing += (_, _) =>
            {
                if (!closedForStream && !switchedToError)
                {
                    userCanceled = true;
                    cts.Cancel();
                }
            };

            var dialogTask = dlg.ShowAsync().AsTask();
            var completedFirst = await Task.WhenAny(connectTask, dialogTask);

            if (completedFirst == connectTask)
            {
                var (ok, msg) = await connectTask;
                RefreshRecentSessions();

                if (!ok && !userCanceled && !closedForStream)
                {
                    switchedToError = true;
                    progressRing.IsActive = false;
                    progressRing.Visibility = Visibility.Collapsed;
                    statusRow.ColumnSpacing = 0;
                    stageText.IsTextSelectionEnabled = true;
                    dlg.Title = LocalizationService.GetString("Assist_ErrorTitle");
                    stageText.Text = msg;
                    dlg.CloseButtonText = LocalizationService.GetString("Assist_OkBtn");
                    await dialogTask;
                }
                else
                {
                    closedForStream = true;
                    dlg.Hide();
                    await dialogTask;
                }
            }
            else
            {
                await dialogTask;
                var (ok, msg) = await connectTask;
                RefreshRecentSessions();
                if (!ok && !userCanceled)
                {
                    await ShowErrorDialogAsync(msg);
                }
            }
        }
        catch (Exception ex)
        {
            await ShowErrorDialogAsync(ex.Message);
        }
        finally
        {
            _activeStageSink = null;
            _activeStreamStartedSink = null;
            _isConnecting = false;
            UpdateConnectButtonState();
            UpdateLanConnectButtonState();
            ClientLiveStatsCard.Visibility = Visibility.Collapsed;
        }
    }
}
