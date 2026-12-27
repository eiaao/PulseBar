using System.Windows;

namespace PulseBar;

public sealed class TrayCardTests
{
    static MonitorArea Screen(int left = 0, int top = 0, int right = 0, int bottom = 0, double scale = 1, int x = 0) =>
        new("test", new(x, 0, 1920, 1080), new(x + left, top, 1920 - left - right, 1080 - top - bottom), scale, true);

    static void Near(MonitorArea m, PixelRect icon, PixelRect want)
    {
        var got = TrayCardLayout.Place(m, icon, new(282, 200));
        Assert.Equal(want, got);
        Assert.True(m.Work.Covers(got));
    }

    /// 任务栏在四条边上，卡片都在图标朝屏幕里的那一侧，不出工作区。
    [Fact]
    public void SitsBesideTheIconOnEveryEdge()
    {
        Near(Screen(bottom: 48), new(1500, 1036, 24, 40), new(1371, 824, 282, 200));
        Near(Screen(bottom: 48), new(1880, 1036, 24, 40), new(1630, 824, 282, 200)); // 靠近角落时往里收
        Near(Screen(top: 48), new(1500, 4, 24, 40), new(1371, 56, 282, 200));
        Near(Screen(left: 60), new(18, 900, 24, 24), new(68, 812, 282, 200));
        Near(Screen(right: 60), new(1878, 900, 24, 24), new(1570, 812, 282, 200));
    }

    /// 副屏的坐标不从零开始，缩放也不同。
    [Fact]
    public void FollowsTheScreenOfTheIcon() => Near(Screen(bottom: 72, scale: 1.5, x: -1920), new(-60, 1014, 36, 60), new(-435, 696, 423, 300));

    /// 自动隐藏的任务栏不占工作区；“隐藏的图标”小窗浮在任务栏上方。
    [Fact]
    public void WorksWhenTheIconIsInsideTheWorkArea()
    {
        Near(Screen(), new(1500, 1036, 24, 40), new(1371, 828, 282, 200));
        Near(Screen(), new(1500, 4, 24, 40), new(1371, 52, 282, 200));
        Near(Screen(bottom: 48), new(1700, 960, 40, 40), new(1579, 752, 282, 200));
    }

    /// 按能用的高度排满以后，卡片不盖住图标，也不出屏幕。
    [Fact]
    public void RoomNeverReachesTheIcon()
    {
        foreach (var (m, icon) in new[] { (Screen(bottom: 72, scale: 1.5), new PixelRect(1500, 1014, 36, 60)), (Screen(bottom: 48), new(1700, 960, 40, 40)), (Screen(top: 48), new(1500, 4, 24, 40)), (Screen(left: 60), new(18, 900, 24, 24)) })
        {
            var card = TrayCardLayout.Place(m, icon, new(282, TrayCardLayout.Room(m, icon)));
            Assert.True(m.Work.Covers(card));
            Assert.False(card.X < icon.Right && icon.X < card.Right && card.Y < icon.Bottom && icon.Y < card.Bottom);
        }
    }

    [Theory]
    [InlineData(5, 200, 5)] // 刚好放下，不用写还有几个
    [InlineData(6, 200, 4)] // 放不下时让出一行
    [InlineData(6, 219, 4)]
    [InlineData(6, 220, 5)]
    [InlineData(0, 200, 0)]
    public void LeavesALineForTheRest(int count, double room, int shown) => Assert.Equal(shown, TrayCardLayout.Shown(count, room, 40, 20));

    /// 有额度的都列出来，只有余额的不列。
    [Fact]
    public void ListsEverySubscriptionWithAQuota()
    {
        QuotaEntry Entry(string id, params QuotaWindow[] windows) => new(new() { Id = id, Provider = id }, new() { Snapshot = new(null, DateTimeOffset.Now) { Windows = [.. windows] } });
        QuotaWindow Left(double percent) => new("w", Msg.Of("window.weekly"), 100 - percent, null, null);
        Assert.Equal(["claude", "codex"], StripCarousel.WithQuota([Entry("claude", Left(0)), Entry("deepseek"), Entry("codex", Left(80)), new(new() { Id = "kimi", Provider = "kimi" }, new())]).Select(e => e.Id));
    }
}
