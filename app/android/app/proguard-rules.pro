# JNI_OnLoad looks up this callback by name and signature. There is no
# managed call site for R8 to see. Keep shrinking the rest of the app.
-keep class app.velum.VpnEngine {
    public static boolean protectSocket(int);
    public static boolean bindProbeSocket(long, int);
    native <methods>;
}
