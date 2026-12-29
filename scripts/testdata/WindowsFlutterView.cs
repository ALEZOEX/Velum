// Loaded by Windows PowerShell only on the disposable desktop runner.
// The pinned Flutter engine serves WM_GETOBJECT/OBJID_CLIENT on FLUTTERVIEW.
// UIA providers are conditional (FLUTTER_ENGINE_USE_UIA). Query MSAA directly.
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using Accessibility;

public sealed class WindowsFlutterView
{
    const uint Client = 0xfffffffc; // OBJID_CLIENT
    const int Self = 0;
    const int PushButton = 0x2b;
    const int Unavailable = 1, Selected = 2, Invisible = 0x8000, Offscreen = 0x10000;

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern IntPtr FindWindowEx(IntPtr parent, IntPtr after, string cls, string name);

    [DllImport("user32.dll")]
    static extern uint GetWindowThreadProcessId(IntPtr handle, out uint process);

    [DllImport("oleacc.dll")]
    static extern int AccessibleObjectFromWindow(IntPtr handle, uint id, ref Guid iid,
        [MarshalAs(UnmanagedType.Interface)] out IAccessible accessible);

    readonly IntPtr parent;
    readonly uint process;
    public string Status { get; private set; }

    public WindowsFlutterView(IntPtr parent, uint process)
    {
        this.parent = parent;
        this.process = process;
    }

    void VerifyOwner(IntPtr hwnd)
    {
        uint owner;
        if (GetWindowThreadProcessId(hwnd, out owner) == 0 || owner != process)
            throw new InvalidOperationException("Unexpected window owner");
    }

    // Only the synthetic rows and group header may have merged labels. Do not log any names.
    public static bool Matches(string label, string name)
    {
        if (String.IsNullOrEmpty(name)) return false;
        if (label == name) return true;
        if (label != "VelumFixtureA" && label != "VelumFixtureB" &&
            label != "VelumFixtureC" && label != "VelumProvider1") return false;
        return Array.IndexOf(name.Split((char[])null, StringSplitOptions.RemoveEmptyEntries), label) >= 0;
    }

    // The Windows bridge maps Flutter's selected flag to STATE_SYSTEM_SELECTED.
    // It does not map isEnabled to kRestriction. Widget tests check disabled taps.
    public static bool ExpectedState(int state, bool selected)
    {
        return (state & (Invisible | Offscreen)) == 0 &&
            ((state & Selected) != 0) == selected &&
            (selected || (state & Unavailable) == 0);
    }

    public bool Probe(string label, bool selected, bool invoke)
    {
        VerifyOwner(parent);
        IntPtr view = FindWindowEx(parent, IntPtr.Zero, "FLUTTERVIEW", null);
        Status = "waiting for Flutter child";
        if (view == IntPtr.Zero) return false;
        VerifyOwner(view);
        Guid iid = typeof(IAccessible).GUID;
        IAccessible root;
        int hr = AccessibleObjectFromWindow(view, Client, ref iid, out root);
        Status = "MSAA root HRESULT " + hr;
        if (hr != 0 || root == null) return false;

        var queue = new Queue<IAccessible>();
        queue.Enqueue(root);
        IAccessible match = null;
        int count = 0, buttons = 0, matches = 0, state = 0;
        try
        {
            while (queue.Count != 0)
            {
                var node = queue.Dequeue();
                int children = node.accChildCount;
                if (++count + queue.Count + children > 1024)
                    throw new InvalidOperationException("Unexpectedly large accessibility tree");
                for (int i = 1; i <= children; i++)
                {
                    var child = node.get_accChild(i) as IAccessible;
                    if (child != null) queue.Enqueue(child);
                }
                object role = node.get_accRole(Self);
                if (!(role is int) || (int)role != PushButton) continue;
                buttons++;
                if (!Matches(label, node.get_accName(Self))) continue;
                matches++;
                int flags = Convert.ToInt32(node.get_accState(Self));
                if ((flags & (Invisible | Offscreen)) != 0) continue;
                if (match != null) throw new InvalidOperationException("Ambiguous visible button");
                match = node;
                state = flags;
            }
        }
        catch (ArgumentException ex)
        {
            // Windows PowerShell 5.1 Add-Type uses the legacy C# compiler.
            if (ex.HResult != unchecked((int)0x80070057)) throw;
            // MSAA can return E_INVALIDARG for a child removed since accChildCount.
            // The CLR maps this HRESULT to ArgumentException.
            Status = "MSAA traversal E_INVALIDARG at node " + count;
            return false;
        }
        catch (COMException ex)
        {
            // A navigation transition can replace the tree during traversal.
            Status = "MSAA traversal HRESULT " + ex.ErrorCode;
            return false;
        }
        Status = String.Format("nodes={0} buttons={1} matches={2} state=0x{3:X}", count, buttons, matches, state);
        if (match == null || !ExpectedState(state, selected)) return false;
        if (invoke)
        {
            if (selected) throw new InvalidOperationException("Cannot invoke selected profile");
            VerifyOwner(view);
            // Do not retry an action if it fails after dispatch.
            match.accDoDefaultAction(Self);
        }
        return true;
    }
}
