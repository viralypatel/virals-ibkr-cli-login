import java.awt.FlowLayout;
import java.awt.GridLayout;
import javax.swing.ButtonGroup;
import javax.swing.JButton;
import javax.swing.JDialog;
import javax.swing.JFrame;
import javax.swing.JLabel;
import javax.swing.JPanel;
import javax.swing.JPasswordField;
import javax.swing.JTextField;
import javax.swing.JToggleButton;
import javax.swing.SwingUtilities;
import javax.swing.Timer;
import javax.swing.event.DocumentEvent;
import javax.swing.event.DocumentListener;

/**
 * Stand-in for the IBKR login UI, used by test/run-fake.py to exercise the agent
 * end to end without a real account. Same Swing building blocks as the real
 * form: Live/Paper toggle buttons, a text field, a password field, a "Log In"
 * button ("Paper Log In" in paper mode) that is enabled only when both fields
 * are filled, then a second-factor dialog.
 *
 * Accepts user "alice" / password "pw" / code "123456". Prints RESULT lines.
 * Rejects other logins with a "Login failed" dialog, except user "inline",
 * which gets the error as text inside the login form. The post-login main
 * window has a search field mentioning "code", which must not be taken for a
 * 2FA prompt.
 */
public class FakeLogin {
    public static void main(String[] args) {
        SwingUtilities.invokeLater(FakeLogin::show);
    }

    static void show() {
        JFrame f = new JFrame("Login");
        JToggleButton live = new JToggleButton("Live Trading", true);
        JToggleButton paper = new JToggleButton("Paper Trading");
        ButtonGroup g = new ButtonGroup();
        g.add(live);
        g.add(paper);
        JTextField user = new JTextField(15);
        JPasswordField pass = new JPasswordField(15);
        JButton login = new JButton("Log In");
        JLabel error = new JLabel(" ");
        login.setEnabled(false);
        paper.addActionListener(e -> login.setText("Paper Log In"));
        live.addActionListener(e -> login.setText("Log In"));
        DocumentListener enable = new DocumentListener() {
            void update() {
                login.setEnabled(!user.getText().isEmpty() && pass.getPassword().length > 0);
            }
            public void insertUpdate(DocumentEvent e) { update(); }
            public void removeUpdate(DocumentEvent e) { update(); }
            public void changedUpdate(DocumentEvent e) { update(); }
        };
        user.getDocument().addDocumentListener(enable);
        pass.getDocument().addDocumentListener(enable);

        login.addActionListener(e -> {
            String mode = paper.isSelected() ? "paper" : "live";
            boolean ok = user.getText().equals("alice") && new String(pass.getPassword()).equals("pw");
            System.out.println("RESULT login user=" + user.getText() + " mode=" + mode + " ok=" + ok);
            if (!ok && user.getText().equals("inline")) {
                error.setText("Invalid username or password.");
                return;
            }
            if (!ok) {
                JDialog d = new JDialog(f, "Login failed");
                d.add(new JLabel("Invalid username or password."));
                d.pack();
                d.setVisible(true);
                return;
            }
            f.setVisible(false);
            // Mimic the server round-trip before the code prompt appears.
            Timer t = new Timer(800, ev -> secondFactor(mode));
            t.setRepeats(false);
            t.start();
        });

        JPanel p = new JPanel(new GridLayout(0, 1));
        JPanel modes = new JPanel(new FlowLayout());
        modes.add(live);
        modes.add(paper);
        p.add(modes);
        p.add(user);
        p.add(pass);
        p.add(login);
        p.add(error);
        f.add(p);
        f.pack();
        f.setDefaultCloseOperation(JFrame.EXIT_ON_CLOSE);
        f.setVisible(true);
    }

    static void secondFactor(String mode) {
        JDialog d = new JDialog((JFrame) null, "Second Factor Authentication");
        JLabel msg = new JLabel("Enter the security code from your device");
        JTextField code = new JTextField(8);
        JButton ok = new JButton("OK");
        ok.addActionListener(e -> {
            boolean good = code.getText().equals("123456");
            System.out.println("RESULT code=" + code.getText() + " ok=" + good);
            if (good) {
                d.dispose();
                JFrame main = new JFrame("Fake main window (" + mode + ")");
                JPanel m = new JPanel(new GridLayout(0, 1));
                m.add(new JLabel("Logged in"));
                m.add(new JLabel("Enter symbol or code"));
                m.add(new JTextField(10));
                main.add(m);
                main.pack();
                main.setDefaultCloseOperation(JFrame.EXIT_ON_CLOSE);
                main.setVisible(true);
            } else {
                msg.setText("Invalid code, try again");
                code.setText("");
            }
        });
        JPanel p = new JPanel(new GridLayout(0, 1));
        p.add(msg);
        p.add(code);
        p.add(ok);
        d.add(p);
        d.pack();
        d.setVisible(true);
    }
}
