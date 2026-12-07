package ibkrclilogin;

import java.awt.Component;
import java.awt.Container;
import java.awt.Dialog;
import java.awt.Frame;
import java.awt.Window;
import java.io.BufferedReader;
import java.io.IOException;
import java.io.Writer;
import java.lang.instrument.Instrumentation;
import java.lang.reflect.InvocationTargetException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.nio.file.StandardOpenOption;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Set;
import java.util.WeakHashMap;
import java.util.concurrent.atomic.AtomicReference;
import java.util.function.Supplier;
import java.util.regex.Pattern;
import javax.swing.AbstractButton;
import javax.swing.JLabel;
import javax.swing.JPasswordField;
import javax.swing.JTextField;
import javax.swing.SwingUtilities;
import javax.swing.text.JTextComponent;

/**
 * Java agent loaded into IB Gateway or TWS with -javaagent. It waits for the
 * login form, selects live/paper mode, fills username and password directly
 * (no synthetic keystrokes), optionally clicks "Log In", then watches for a
 * second-factor code prompt and asks the launching script for the code.
 *
 * Talks to ibkr-cli-login.sh through a private run directory (agent option dir=...):
 *   dir/in      FIFO, script -> agent: username, password, then any 2FA codes (one per line)
 *   dir/status  agent -> script, one message per line: "info ...", "need-code ...",
 *               "done ...", "fail ..."
 *   dir/dump    component trees, only with the "dump" option (never field contents)
 *
 * Agent options (comma separated, not secret): dir=PATH, mode=live|paper, submit, dump.
 */
public final class LoginAgent {
    private static final long FORM_TIMEOUT_MS = 120_000;
    private static final long AFTER_LOGIN_TIMEOUT_MS = 240_000;
    private static final long POLL_MS = 300;
    private static final int MAX_CODE_ATTEMPTS = 3;

    private static final Pattern CODE_WORDS = Pattern.compile(
            "second factor|two.?factor|2fa|authenticat|security code|verification|one.?time|passcode|challenge|code",
            Pattern.CASE_INSENSITIVE);
    private static final Pattern REJECT_WORDS = Pattern.compile(
            "fail|invalid|incorrect|denied|locked|not recogni[sz]ed", Pattern.CASE_INSENSITIVE);
    private static final Set<String> CONFIRM_LABELS = Set.of(
            "ok", "submit", "continue", "verify", "login", "confirm", "send");

    private static Path dir;
    private static boolean dumpEnabled;

    private LoginAgent() {}

    public static void premain(String args, Instrumentation inst) {
        String mode = "live";
        boolean submit = false;
        for (String opt : args == null ? new String[0] : args.split(",")) {
            if (opt.startsWith("dir=")) {
                dir = Paths.get(opt.substring(4));
            } else if (opt.startsWith("mode=")) {
                mode = opt.substring(5);
            } else if (opt.equals("submit")) {
                submit = true;
            } else if (opt.equals("dump")) {
                dumpEnabled = true;
            }
        }
        if (dir == null) {
            System.err.println("[ibkr-cli-login-agent] no dir= option; doing nothing");
            return;
        }
        final String m = mode;
        final boolean s = submit;
        Thread t = new Thread(() -> run(m, s), "ibkr-cli-login-agent");
        t.setDaemon(true);
        t.start();
    }

    // ------------------------------------------------------------------ flow

    private static void run(String mode, boolean submit) {
        char[] pass = null;
        try (BufferedReader in = Files.newBufferedReader(dir.resolve("in"), StandardCharsets.UTF_8)) {
            String user = in.readLine();
            String p = in.readLine();
            if (user == null || p == null) {
                send("fail", "no credentials received");
                return;
            }
            pass = p.toCharArray();

            LoginForm form = waitFor(LoginAgent::findLoginForm, FORM_TIMEOUT_MS);
            if (form == null) {
                onEdt(() -> { dumpAll("login form not found"); return null; });
                send("fail", "login form not found within " + FORM_TIMEOUT_MS / 1000 + "s");
                return;
            }
            onEdt(() -> { dump(form.window, "login form"); return null; });

            String modeResult = onEdt(() -> selectMode(form, mode));
            if (modeResult.startsWith("fail")) {
                send("fail", modeResult.substring(5));
                return;
            }
            send("info", modeResult);
            Thread.sleep(500); // let the form settle after a mode switch

            // Re-find the fields: switching mode may rebuild the form.
            LoginForm f = waitFor(LoginAgent::findLoginForm, 5_000);
            if (f == null) {
                send("fail", "login form disappeared after selecting " + mode + " mode");
                return;
            }
            final char[] pw = pass;
            onEdt(() -> {
                f.user.setText(user);
                f.pass.setText(new String(pw));
                return null;
            });
            send("info", "filled username and password in '" + title(f.window) + "'");
            if (!submit) {
                send("done", "form filled, not submitted");
                return;
            }

            // Snapshot windows and the form's text before clicking: a rejection
            // (new dialog or new text in the form) can appear during the click.
            Set<Window> seen = Collections.newSetFromMap(new WeakHashMap<>());
            Set<String> formText = onEdt(() -> textParts(f.window));
            String click = onEdt(() -> {
                if (f.login == null) {
                    return "no 'Log In' button found";
                }
                if (!f.login.isEnabled()) {
                    return "'Log In' button is disabled";
                }
                seen.addAll(Arrays.asList(Window.getWindows()));
                f.login.doClick();
                return null;
            });
            if (click != null) {
                send("fail", click);
                return;
            }
            send("info", "clicked 'Log In'");
            watchAfterLogin(f, in, seen, formText);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        } catch (Exception e) {
            send("fail", "agent error: " + e);
        } finally {
            if (pass != null) {
                Arrays.fill(pass, '\0');
            }
        }
    }

    /**
     * After Log In: report new windows (errors, IBKR Mobile prompts), answer
     * code prompts with codes from the script, and finish once the login form
     * has been gone for a few seconds.
     */
    private static void watchAfterLogin(LoginForm form, BufferedReader in, Set<Window> seen,
            Set<String> formTextBefore) throws Exception {
        long deadline = System.currentTimeMillis() + AFTER_LOGIN_TIMEOUT_MS;
        long formGoneSince = 0;
        int attempts = 0;
        long lastCodeAt = 0;

        while (System.currentTimeMillis() < deadline) {
            // Report windows that appeared since the click.
            List<String> newWindows = onEdt(() -> {
                List<String> msgs = new ArrayList<>();
                for (Window w : Window.getWindows()) {
                    if (w.isShowing() && seen.add(w)) {
                        dump(w, "new window");
                        String text = visibleText(w);
                        msgs.add("window '" + title(w) + "'" + (text.isEmpty() ? "" : ": " + text));
                    }
                }
                return msgs;
            });
            for (String m : newWindows) {
                send("info", m);
            }

            // A code prompt?
            CodePrompt prompt = onEdt(() -> findCodePrompt(form));

            // While the form is still up, a new window or new text in the form
            // saying the login was rejected: stop now.
            boolean formUp = onEdt(() -> form.user.isShowing() && form.pass.isShowing());
            if (prompt == null && formUp) {
                List<String> candidates = new ArrayList<>(newWindows);
                Set<String> formText = onEdt(() -> textParts(form.window));
                formText.removeAll(formTextBefore);
                candidates.addAll(formText);
                for (String m : candidates) {
                    if (REJECT_WORDS.matcher(m).find()) {
                        send("fail", "login rejected: " + m);
                        return;
                    }
                }
            }
            if (prompt != null && System.currentTimeMillis() - lastCodeAt > 3_000) {
                if (attempts >= MAX_CODE_ATTEMPTS) {
                    send("fail", "code prompt still showing after " + MAX_CODE_ATTEMPTS + " attempts");
                    return;
                }
                attempts++;
                send("need-code", prompt.text);
                String code = in.readLine();
                if (code == null || code.isBlank()) {
                    send("fail", "no code entered");
                    return;
                }
                String r = onEdt(() -> submitCode(prompt, code.trim()));
                send("info", r);
                lastCodeAt = System.currentTimeMillis();
                deadline = Math.max(deadline, lastCodeAt + 60_000);
                continue;
            }

            boolean formShowing = onEdt(() -> form.user.isShowing() && form.pass.isShowing());
            if (formShowing) {
                formGoneSince = 0;
            } else if (formGoneSince == 0) {
                formGoneSince = System.currentTimeMillis();
            } else if (prompt == null && System.currentTimeMillis() - formGoneSince > 5_000) {
                send("done", "login form closed: logged in");
                return;
            }
            Thread.sleep(POLL_MS);
        }
        send("fail", "still not logged in after " + AFTER_LOGIN_TIMEOUT_MS / 1000 + "s (see messages above)");
    }

    // -------------------------------------------------------------- finding

    private static final class LoginForm {
        Window window;
        JTextField user;
        JPasswordField pass;
        AbstractButton login; // "Log In", or "Paper Log In" in paper mode
    }

    private static final class CodePrompt {
        JTextComponent field;
        AbstractButton confirm;
        String text;
    }

    /** Runs on the EDT. A window with a showing password field + text field. */
    private static LoginForm findLoginForm() {
        for (Window w : Window.getWindows()) {
            if (!w.isShowing()) {
                continue;
            }
            LoginForm f = new LoginForm();
            f.window = w;
            for (Component c : components(w)) {
                if (!c.isShowing()) {
                    continue;
                }
                if (c instanceof JPasswordField && ((JPasswordField) c).isEditable()) {
                    f.pass = f.pass == null ? (JPasswordField) c : f.pass;
                } else if (c instanceof JTextField && ((JTextField) c).isEditable()) {
                    f.user = f.user == null ? (JTextField) c : f.user;
                } else if (c instanceof AbstractButton && norm(((AbstractButton) c).getText()).endsWith("login")) {
                    f.login = (AbstractButton) c;
                }
            }
            if (f.user != null && f.pass != null) {
                return f;
            }
        }
        return null;
    }

    /** Runs on the EDT. Clicks the "Live Trading" / "Paper Trading" choice. */
    private static String selectMode(LoginForm form, String mode) {
        String want = mode.equals("paper") ? "papertrading" : "livetrading";
        for (Component c : components(form.window)) {
            if (c instanceof AbstractButton && c.isShowing()
                    && norm(((AbstractButton) c).getText()).equals(want)) {
                AbstractButton b = (AbstractButton) c;
                if (!b.isSelected()) {
                    b.doClick();
                }
                return "selected " + b.getText();
            }
        }
        if (mode.equals("live")) {
            return "no trading-mode choice found; assuming live";
        }
        return "fail 'Paper Trading' choice not found on the login form";
    }

    /**
     * Runs on the EDT. An empty editable text field in a dialog (or the login
     * window) whose text asks for a code. Main application windows are skipped:
     * they can have search fields and mention "code" without being a prompt.
     */
    private static CodePrompt findCodePrompt(LoginForm form) {
        for (Window w : Window.getWindows()) {
            if (!w.isShowing() || !(w instanceof Dialog || w == form.window)) {
                continue;
            }
            String text = visibleText(w);
            if (!CODE_WORDS.matcher(text + " " + title(w)).find()) {
                continue;
            }
            CodePrompt p = new CodePrompt();
            for (Component c : components(w)) {
                if (!c.isShowing() || c == form.user || c == form.pass) {
                    continue;
                }
                if (c instanceof JTextField && ((JTextField) c).isEditable() && p.field == null) {
                    p.field = (JTextField) c;
                } else if (c instanceof AbstractButton && c.isEnabled()
                        && CONFIRM_LABELS.contains(norm(((AbstractButton) c).getText()))) {
                    p.confirm = (AbstractButton) c;
                }
            }
            if (p.field != null && p.field.getText().isEmpty()) {
                p.text = ("'" + title(w) + "' " + text).trim();
                return p;
            }
        }
        return null;
    }

    /** Runs on the EDT. */
    private static String submitCode(CodePrompt p, String code) {
        p.field.setText(code);
        if (p.confirm != null && p.confirm.isEnabled()) {
            p.confirm.doClick();
            return "entered code and clicked '" + p.confirm.getText() + "'";
        }
        if (p.field instanceof JTextField) {
            ((JTextField) p.field).postActionEvent(); // same as pressing Enter
            return "entered code and pressed Enter";
        }
        return "entered code (no button found)";
    }

    // -------------------------------------------------------------- helpers

    private static List<Component> components(Component root) {
        List<Component> out = new ArrayList<>();
        collect(root, out);
        return out;
    }

    private static void collect(Component c, List<Component> out) {
        out.add(c);
        if (c instanceof Container) {
            for (Component child : ((Container) c).getComponents()) {
                collect(child, out);
            }
        }
    }

    /** Label and read-only text in a window, HTML stripped, capped in length. */
    private static String visibleText(Window w) {
        String s = String.join(" | ", textParts(w));
        return s.length() > 300 ? s.substring(0, 300) + "…" : s;
    }

    /** The distinct pieces of label and read-only text showing in a window. */
    private static Set<String> textParts(Window w) {
        Set<String> parts = new LinkedHashSet<>();
        for (Component c : components(w)) {
            if (!c.isShowing()) {
                continue;
            }
            String t = null;
            if (c instanceof JLabel) {
                t = ((JLabel) c).getText();
            } else if (c instanceof JTextComponent && !((JTextComponent) c).isEditable()
                    && !(c instanceof JPasswordField)) {
                t = ((JTextComponent) c).getText();
            }
            if (t != null) {
                t = t.replaceAll("<[^>]*>", " ").replaceAll("\\s+", " ").trim();
                if (!t.isEmpty()) {
                    parts.add(t);
                }
            }
        }
        return parts;
    }

    private static String norm(String s) {
        return s == null ? "" : s.replaceAll("\\s+", "").toLowerCase(Locale.ROOT);
    }

    private static String title(Window w) {
        if (w instanceof Frame) {
            return ((Frame) w).getTitle();
        }
        if (w instanceof Dialog) {
            return ((Dialog) w).getTitle();
        }
        return w.getClass().getSimpleName();
    }

    private static <T> T waitFor(Supplier<T> finder, long timeoutMs) throws Exception {
        long deadline = System.currentTimeMillis() + timeoutMs;
        while (System.currentTimeMillis() < deadline) {
            T r = onEdt(finder::get);
            if (r != null) {
                return r;
            }
            Thread.sleep(POLL_MS);
        }
        return null;
    }

    private interface EdtTask<T> {
        T call();
    }

    private static <T> T onEdt(EdtTask<T> task) throws InterruptedException {
        AtomicReference<T> ref = new AtomicReference<>();
        try {
            SwingUtilities.invokeAndWait(() -> ref.set(task.call()));
        } catch (InvocationTargetException e) {
            throw new IllegalStateException(e.getCause());
        }
        return ref.get();
    }

    // ------------------------------------------------------------ reporting

    private static synchronized void send(String kind, String msg) {
        String line = kind + " " + msg.replace('\n', ' ') + "\n";
        write("status", line);
        System.err.print("[ibkr-cli-login-agent] " + line);
    }

    private static void dumpAll(String why) {
        if (!dumpEnabled) {
            return;
        }
        for (Window w : Window.getWindows()) {
            dump(w, why);
        }
    }

    /** Component tree of a window. Shows label/button text, never text-field contents. */
    private static void dump(Window w, String why) {
        if (!dumpEnabled) {
            return;
        }
        StringBuilder sb = new StringBuilder("=== " + why + ": '" + title(w) + "'\n");
        dumpTree(w, 0, sb);
        write("dump", sb.toString());
    }

    private static void dumpTree(Component c, int depth, StringBuilder sb) {
        sb.append("  ".repeat(depth)).append(c.getClass().getName());
        if (c.getName() != null) {
            sb.append(" name=").append(c.getName());
        }
        if (c instanceof AbstractButton) {
            AbstractButton b = (AbstractButton) c;
            sb.append(" text='").append(b.getText()).append("' selected=").append(b.isSelected());
        } else if (c instanceof JLabel) {
            sb.append(" text='").append(((JLabel) c).getText()).append('\'');
        } else if (c instanceof JTextComponent) {
            sb.append(" editable=").append(((JTextComponent) c).isEditable());
        }
        sb.append(c.isShowing() ? " showing" : " hidden").append('\n');
        if (c instanceof Container) {
            for (Component child : ((Container) c).getComponents()) {
                dumpTree(child, depth + 1, sb);
            }
        }
    }

    private static void write(String file, String text) {
        try (Writer w = Files.newBufferedWriter(dir.resolve(file), StandardCharsets.UTF_8,
                StandardOpenOption.CREATE, StandardOpenOption.APPEND)) {
            w.write(text);
        } catch (IOException e) {
            System.err.println("[ibkr-cli-login-agent] cannot write " + file + ": " + e);
        }
    }
}
