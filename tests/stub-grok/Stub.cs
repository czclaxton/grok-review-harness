using System;
using System.IO;
using System.Text;
using System.Threading;
using System.Security.Cryptography;

// No network, subprocess, or real CLI dependency. All writes use the test fixture's home/trace.
class Stub {
    static string Q(string value) { return "\"" + (value ?? "").Replace("\\", "\\\\").Replace("\"", "\\\"").Replace("\r", "\\r").Replace("\n", "\\n") + "\""; }
    static string Hash(string path) { using (var sha = SHA256.Create()) return BitConverter.ToString(sha.ComputeHash(File.ReadAllBytes(path))).Replace("-", ""); }
    static int Main(string[] args) {
        string mode = Environment.GetEnvironmentVariable("GROK_STUB_MODE") ?? "normal";
        bool inspect = args.Length > 0 && args[0] == "inspect";
        string trace = Environment.GetEnvironmentVariable("GROK_STUB_TRACE");
        string cwd = Environment.CurrentDirectory;
        if (!String.IsNullOrEmpty(trace)) {
            string[] quoted = Array.ConvertAll(args, Q);
            string json = "{\"inspect\":" + (inspect ? "true" : "false") + ",\"args\":[" + String.Join(",", quoted) + "],\"home\":" + Q(Environment.GetEnvironmentVariable("HOME")) + ",\"profile\":" + Q(Environment.GetEnvironmentVariable("USERPROFILE")) + ",\"grokHome\":" + Q(Environment.GetEnvironmentVariable("GROK_HOME")) + ",\"memory\":" + Q(Environment.GetEnvironmentVariable("GROK_MEMORY")) + ",\"xai\":" + Q(Environment.GetEnvironmentVariable("XAI_API_KEY")) + ",\"deployment\":" + Q(Environment.GetEnvironmentVariable("GROK_DEPLOYMENT_KEY")) + ",\"indexHash\":" + Q(Hash(Path.Combine(cwd,"_manifest.json"))) + "}";
            File.AppendAllText(trace, json + "\n");
        }
        string home = Environment.GetEnvironmentVariable("GROK_HOME");
        foreach (string sub in new string[] { "sessions", "memory-v2/workspaces" }) {
            string folder = Path.Combine(home, sub, "stub-" + new DirectoryInfo(cwd).Name);
            Directory.CreateDirectory(folder);
            File.WriteAllText(Path.Combine(folder,"transcript.txt"), "fixture only");
        }
        if (inspect) {
            if (mode == "inspect-invalid") { Console.WriteLine("not-json"); return 0; }
            if (mode == "inspect-missing") { Console.WriteLine("{}"); return 0; }
            Console.WriteLine("{\"grokVersion\":\"stub-1\",\"projectInstructions\":" + (mode == "leak" ? "[\"fixture-rule\"]" : "[]") + ",\"hooks\":" + (mode == "leak-hooks" ? "[\"fixture\"]" : "[]") + ",\"mcpServers\":" + (mode == "leak-mcp" ? "[\"fixture\"]" : "[]") + ",\"plugins\":" + (mode == "leak-plugins" ? "[\"fixture\"]" : "[]") + ",\"permissions\":{\"sources\":" + (mode == "leak-permissions" ? "[\"fixture\"]" : "[]") + "}}");
            return 0;
        }
        if (mode == "sleep") Thread.Sleep(15000);
        if (mode == "slow") Thread.Sleep(1200);
        if (mode == "invalid") { Console.WriteLine("not-json"); return 0; }
        Console.WriteLine("{\"text\":" + Q(mode == "empty" ? "" : "Fixture review.") + ",\"stopReason\":" + Q(mode == "cancelled" ? "cancelled" : "end_turn") + ",\"modelUsage\":{\"stub-model\":{}},\"total_cost_usd\":0.125,\"indexHashAfter\":" + Q(Hash(Path.Combine(cwd,"_manifest.json"))) + "}");
        return mode == "nonzero" ? 7 : 0;
    }
}
