using System;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows.Forms;

public static class GuardTray {
    [DllImport("user32.dll")] static extern bool DestroyIcon(IntPtr h);
    sealed class Snapshot {
        public int level; public string title, network, mode;
    }
    static volatile Snapshot current = new Snapshot { level=1,title="正在检查",network="等待探测",mode="正在检查" };
    static volatile bool stop;
    static volatile string error;
    public static string Error { get {return error;} }
    static string root,ver;
    public static void Publish(int level,string title,string network,string mode) {
        current=new Snapshot{level=level,title=title,network=network,mode=mode};
    }
    public static void Start(string dir,string version) {
        root=dir;ver=version;stop=false;
        Thread worker=new Thread(new ThreadStart(delegate {
            try { Run(); } catch(Exception ex) { error=ex.GetType().Name; }
        }));
        worker.IsBackground=true;
        worker.SetApartmentState(ApartmentState.STA);
        worker.Start();
    }
    public static void Close(){stop=true;}
    static void Open(string item){
        try {
            var p=new ProcessStartInfo(Path.Combine(root,item));
            p.WorkingDirectory=root;p.UseShellExecute=true;
            Process.Start(p);
        } catch { MessageBox.Show("请检查安装目录中的文件是否完整。","安全接入守护"); }
    }
    public static Icon Shield(int level) {
        using(var bmp=new Bitmap(32,32))
        using(var g=Graphics.FromImage(bmp))
        using(var brush=new SolidBrush(level==0?Color.FromArgb(0,145,94):level==1?Color.FromArgb(209,125,6):Color.FromArgb(210,45,58)))
        using(var pen=new Pen(Color.White,3.3f)){
            g.SmoothingMode=SmoothingMode.AntiAlias;
            var pts=new Point[]{new Point(16,1),new Point(30,6),new Point(28,20),new Point(24,26),new Point(16,31),new Point(8,26),new Point(4,20),new Point(2,6)};
            g.FillPolygon(brush,pts);g.DrawPolygon(Pens.White,pts);
            pen.StartCap=pen.EndCap=LineCap.Round;
            if(level==0)g.DrawLines(pen,new Point[]{new Point(9,15),new Point(14,20),new Point(23,10)});
            if(level==1){g.DrawLine(pen,16,9,16,16);g.FillEllipse(Brushes.White,14,20,4,4);}
            if(level==2){g.DrawLine(pen,11,10,21,20);g.DrawLine(pen,21,10,11,20);}
            IntPtr h=bmp.GetHicon();
            try{return (Icon)Icon.FromHandle(h).Clone();}finally{DestroyIcon(h);}
        }
    }
    static void Run(){
        using(var green=Shield(0))
        using(var yellow=Shield(1))
        using(var red=Shield(2))
        using(var icon=new NotifyIcon())
        using(var menu=new ContextMenuStrip())
        using(var timer=new System.Windows.Forms.Timer()){
            var caption=menu.Items.Add("安全接入守护 v"+ver);
            var line=menu.Items.Add("正在检查");var net=menu.Items.Add("等待探测");var engine=menu.Items.Add("正在检查");
            menu.Items.Add(new ToolStripSeparator());
            menu.Items.Add("查看详细状态",null,delegate{Open("status.cmd");});
            menu.Items.Add("打开日志目录",null,delegate{Open("logs");});
            menu.Items.Add("设置备用密码",null,delegate{Open("设置备用密码.cmd");});
            menu.Items.Add(new ToolStripSeparator());
            var notify=new ToolStripMenuItem("本次运行显示通知"){Checked=true,CheckOnClick=true};
            menu.Items.Add(notify);
            icon.ContextMenuStrip=menu;icon.DoubleClick+=delegate{Open("status.cmd");};
            icon.Icon=yellow;icon.Text=caption.Text;icon.Visible=true;
            string prev="";int old=-1;DateTime last=DateTime.MinValue;
            timer.Interval=750;
            timer.Tick+=delegate{
                try{
                    if(stop){icon.Visible=false;Application.ExitThread();return;}
                    var s=current;
                    line.Text=s.title;net.Text="内网 · "+s.network;engine.Text="识别 · "+s.mode;
                    if(prev==s.title)return;
                    icon.Icon=s.level==0?green:s.level==1?yellow:red;
                    icon.Text=caption.Text+" · "+s.title;
                    bool restored=old==2 && s.level==0;
                    if(notify.Checked && s.title!="正在检查" && (s.level==2 || restored || s.title.Contains("探测异常") || (old==1 && prev.Contains("探测异常") && s.level==0)) &&
                      (restored || (DateTime.UtcNow-last).TotalSeconds>=60)){
                        icon.ShowBalloonTip(5000,caption.Text,s.title+"。右键盾牌可查看详情。",s.level==0?ToolTipIcon.Info:ToolTipIcon.Warning);
                        last=DateTime.UtcNow;
                    }
                    old=s.level;prev=s.title;
                }catch(Exception ex){error=ex.GetType().Name;Application.ExitThread();}
            };
            timer.Start();Application.Run();
        }
    }
}
