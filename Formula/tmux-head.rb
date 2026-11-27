class TmuxHead < Formula
  desc "Terminal multiplexer"
  homepage "https://tmux.github.io/"
  license "ISC"

  livecheck do
    url :stable
    regex(/v?(\d+(?:\.\d+)+[a-z]?)/i)
    strategy :github_latest
  end

  head do
    url "https://github.com/tmux/tmux.git", branch: "master"

    depends_on "autoconf" => :build
    depends_on "automake" => :build
    depends_on "libtool" => :build
  end

  depends_on "pkgconf" => :build
  depends_on "libevent-head"
  depends_on "ncurses-head"
  depends_on "utf8proc-head"

  uses_from_macos "bison" => :build # for yacc

  patch :DATA

  def install
    system "sh", "autogen.sh" if build.head?

    args = %W[
      --disable-asan
      --enable-sixel
      --disable-jemalloc
      --sysconfdir=#{etc}
      --enable-utf8proc=yes
    ]

    ENV["LIBEVENT_CFLAGS"] = "-I#{formula_opt_include("libevent-head")}"
    ENV["LIBEVENT_CORE_CFLAGS"] = "-I#{formula_opt_include("libevent-head")}"
    ENV["LIBEVENT_CORE_LIBS"] = "#{formula_opt_lib("libevent-head")}/libevent_core.a"
    ENV["LIBEVENT_LIBS"] = "#{formula_opt_lib("libevent-head")}/libevent.a"
    ENV["LIBNCURSESW_CFLAGS"] = "-I#{formula_opt_include("ncurses-head")} -I#{formula_opt_include("ncurses-head")}/ncursesw"
    ENV["LIBNCURSESW_LIBS"] = "#{formula_opt_lib("ncurses-head")}/libncursesw.a"
    ENV["LIBUTF8PROC_CFLAGS"] = "-I#{formula_opt_include("utf8proc-head")}"
    ENV["LIBUTF8PROC_LIBS"] = "#{formula_opt_lib("utf8proc-head")}/libutf8proc.a"

    if Hardware::CPU.intel?
      cflags  = "-march=x86-64-v4 -O3 -flto -std=c2x -DNDEBUG"
      ldflags = "-march=x86-64-v4 -O3 -lresolv -flto"
    else
      cpu = `sysctl -n machdep.cpu.brand_string | awk '{ print tolower($1"-"$2) }'`.chomp
      cflags = "-mcpu=#{cpu} -O3 -flto -std=c2x -DNDEBUG"
      ldflags = "-mcpu=#{cpu} -O3 -lresolv -flto"
    end
    cppflags = "-DNDEBUG"
    ENV.append "CFLAGS", *cflags
    ENV.append "LDFLAGS", *ldflags
    ENV.append "CPPFLAGS", *cppflags

    system "./configure", *args, *std_configure_args
    system "make", "install"

    pkgshare.install "example_tmux.conf"
  end

  def caveats
    <<~EOS
      Example configuration has been installed to:
        #{opt_pkgshare}
    EOS
  end

  test do
    system bin/"tmux", "-V"

    require "pty"

    socket = testpath/tap.user
    PTY.spawn bin/"tmux", "-S", socket, "-f", File::NULL
    sleep 10

    assert_path_exists socket
    assert_predicate socket, :socket?
    assert_equal "no server running on #{socket}", shell_output("#{bin}/tmux -S#{socket} list-sessions 2>&1", 1).chomp
  end
end

__END__
diff --git a/client.c b/client.c
index c9a2253b..18664b9c 100644
--- a/client.c
+++ b/client.c
@@ -446,10 +446,11 @@ client_send_identify(const char *ttynam, const char *termname, char **caps,
 {
 	char	**ss;
 	size_t	  sslen;
-	int	  fd;
+	int	  fd, oobfd;
 	uint64_t  flags = client_flags;
 	pid_t	  pid;
 	u_int	  i;
+	const char *oobenv, *errstr;
 
 	proc_send(client_peer, MSG_IDENTIFY_LONGFLAGS, -1, &flags, sizeof flags);
 	proc_send(client_peer, MSG_IDENTIFY_LONGFLAGS, -1, &client_flags,
@@ -475,6 +476,23 @@ client_send_identify(const char *ttynam, const char *termname, char **caps,
 		fatal("dup failed");
 	proc_send(client_peer, MSG_IDENTIFY_STDOUT, fd, NULL, 0);
 
+	/*
+	 * R3T M0: hand the kitty OOB channel fd to the server (the process
+	 * that writes this client's tty), then scrub both gate variables
+	 * BEFORE the environ loop below so neither the session environment
+	 * nor any pane ever sees the booby-trap variable.
+	 */
+	if ((oobenv = getenv("KITTY_TUI_OOB_FD")) != NULL) {
+		oobfd = strtonum(oobenv, 0, 0x7fffffff, &errstr);
+		if (errstr == NULL && (fd = dup(oobfd)) != -1) {
+			proc_send(client_peer, MSG_IDENTIFY_KITTYOOB, fd,
+			    NULL, 0);
+			close(oobfd);
+		}
+		unsetenv("KITTY_TUI_OOB_FD");
+	}
+	unsetenv("KITTY_ENABLE_TUI_OOB");
+
 	pid = getpid();
 	proc_send(client_peer, MSG_IDENTIFY_CLIENTPID, -1, &pid, sizeof pid);
 
diff --git a/compat.h b/compat.h
index 7f67cb99..43f6a5d4 100644
--- a/compat.h
+++ b/compat.h
@@ -458,6 +458,7 @@ int		 systemd_move_to_new_cgroup(char **);
 int		 utf8proc_wcwidth(int);
 int		 utf8proc_mbtowc(int *, const char *, size_t);
 int		 utf8proc_wctomb(char *, int);
+int		 utf8proc_grapheme_breakable(const char *, size_t, int);
 #endif
 
 #ifdef NEED_FUZZING
diff --git a/compat/utf8proc.c b/compat/utf8proc.c
index b5b0caf3..c56b2951 100644
--- a/compat/utf8proc.c
+++ b/compat/utf8proc.c
@@ -66,3 +66,31 @@ utf8proc_wctomb(char *s, int wc)
 		return (-1);
 	return (utf8proc_encode_char(wc, s));
 }
+
+/*
+ * Is a grapheme cluster break permitted between the last codepoint of buf and
+ * next? Break state is replayed across the whole buffer so that stateful
+ * rules such as GB9c (Indic conjuncts) and GB11 (emoji ZWJ) apply.
+ */
+int
+utf8proc_grapheme_breakable(const char *buf, size_t len, int next)
+{
+	utf8proc_int32_t	state = 0, cp, last = -1;
+	utf8proc_ssize_t	off = 0, n;
+
+	while (off < (utf8proc_ssize_t)len) {
+		n = utf8proc_iterate((const utf8proc_uint8_t *)buf + off,
+		    len - off, &cp);
+		if (n <= 0 || cp < 0)
+			return (1);
+		if (last >= 0)
+			(void)utf8proc_grapheme_break_stateful(last, cp,
+			    &state);
+		last = cp;
+		off += n;
+	}
+	if (last < 0)
+		return (1);
+	return (utf8proc_grapheme_break_stateful(last,
+	    (utf8proc_int32_t)next, &state));
+}
diff --git a/format.c b/format.c
index 7d2ed8b5..5c38d68c 100644
--- a/format.c
+++ b/format.c
@@ -1674,6 +1674,26 @@ format_cb_client_last_session(struct format_tree *ft)
 	return (NULL);
 }
 
+/* Callback for client_kitty_oob (R3T M1 soak observability). */
+static void *
+format_cb_client_kitty_oob(struct format_tree *ft)
+{
+	struct client	*c = ft->c;
+	char		*s;
+
+	if (c == NULL)
+		return (NULL);
+	if (c->oob_armed)
+		return (xstrdup("armed"));
+	if (c->oob_failopens > 0) {
+		xasprintf(&s, "fallback:%d", c->oob_failopens);
+		return (s);
+	}
+	if (!options_get_number(global_options, "kitty-oob"))
+		return (xstrdup("off"));
+	return (xstrdup("none"));
+}
+
 /* Callback for client_name. */
 static void *
 format_cb_client_name(struct format_tree *ft)
@@ -2549,6 +2569,31 @@ format_cb_pane_id(struct format_tree *ft)
 	return (NULL);
 }
 
+/* Callback for pane_kitty_oob (R3T M2 pane-hop observability).
+ * M2b: handshake-free lane -- armed means payload bytes seen.
+ */
+static void *
+format_cb_pane_kitty_oob(struct format_tree *ft)
+{
+	struct window_pane	*wp = ft->wp;
+	char			*s;
+
+	if (wp == NULL)
+		return (NULL);
+	if (wp->oob_event != NULL && wp->oob_bytes > 0) {
+		xasprintf(&s, "armed r=%u b=%llu pty=%u", wp->oob_reads,
+		    (unsigned long long)wp->oob_bytes, wp->pty_reads);
+		return (s);
+	}
+	if (wp->oob_event != NULL)
+		xasprintf(&s, "offered pty=%u", wp->pty_reads);
+	else if (wp->oob_broken)
+		xasprintf(&s, "fallback pty=%u", wp->pty_reads);
+	else
+		xasprintf(&s, "none pty=%u", wp->pty_reads);
+	return (s);
+}
+
 /* Callback for pane_index. */
 static void *
 format_cb_pane_index(struct format_tree *ft)
@@ -3791,6 +3836,9 @@ static const struct format_table_entry format_table[] = {
 	{ "client_key_table", FORMAT_TABLE_STRING,
 	  format_cb_client_key_table
 	},
+	{ "client_kitty_oob", FORMAT_TABLE_STRING,
+	  format_cb_client_kitty_oob
+	},
 	{ "client_last_session", FORMAT_TABLE_STRING,
 	  format_cb_client_last_session
 	},
@@ -4055,6 +4103,9 @@ static const struct format_table_entry format_table[] = {
 	{ "pane_key_mode", FORMAT_TABLE_STRING,
 	  format_cb_pane_key_mode
 	},
+	{ "pane_kitty_oob", FORMAT_TABLE_STRING,
+	  format_cb_pane_kitty_oob
+	},
 	{ "pane_last", FORMAT_TABLE_STRING,
 	  format_cb_pane_last
 	},
diff --git a/grid-view.c b/grid-view.c
index b9d7266d..b66d927a 100644
--- a/grid-view.c
+++ b/grid-view.c
@@ -179,6 +179,51 @@ grid_view_scroll_region_down(struct grid *gd, u_int rupper, u_int rlower,
 #endif
 }
 
+/*
+ * Scroll a rectangular region bounded by both a vertical [rupper, rlower] and a
+ * horizontal [left, right] range. Used when left-right margins are active: only
+ * the cells inside the column range move, and the region never scrolls into
+ * history (matching xterm, where a margined scroll stays on screen). "up"
+ * selects the direction; "n" is the number of lines.
+ */
+void
+grid_view_scroll_pad_region(struct grid *gd, u_int rupper, u_int rlower,
+    u_int left, u_int right, int up, u_int n, u_int bg)
+{
+	struct grid_cell	 gc;
+	u_int			 nx, y, x, src;
+
+	if (n == 0 || rupper > rlower || left > right)
+		return;
+	if (n > rlower - rupper + 1)
+		n = rlower - rupper + 1;
+	nx = right + 1 - left;
+
+	if (up) {
+		/* Move each row up by n, top to bottom. */
+		for (y = rupper; y + n <= rlower; y++) {
+			src = y + n;
+			for (x = left; x <= right; x++) {
+				grid_view_get_cell(gd, x, src, &gc);
+				grid_view_set_cell(gd, x, y, &gc);
+			}
+		}
+		/* Clear the freed rows at the bottom of the region. */
+		grid_view_clear(gd, left, rlower + 1 - n, nx, n, bg);
+	} else {
+		/* Move each row down by n, bottom to top. */
+		for (y = rlower + 1; y-- > rupper + n;) {
+			src = y - n;
+			for (x = left; x <= right; x++) {
+				grid_view_get_cell(gd, x, src, &gc);
+				grid_view_set_cell(gd, x, y, &gc);
+			}
+		}
+		/* Clear the freed rows at the top of the region. */
+		grid_view_clear(gd, left, rupper, nx, n, bg);
+	}
+}
+
 /* Insert lines. */
 void
 grid_view_insert_lines(struct grid *gd, u_int py, u_int ny, u_int bg)
@@ -289,6 +334,112 @@ grid_view_insert_cells(struct grid *gd, u_int px, u_int py, u_int nx, u_int bg)
 	grid_clear(gd, px, py, nx, 1, bg);
 }
 
+/*
+ * Blank a wide-character cell that has been split by a horizontal margin: a
+ * leading cell whose padding would fall at or past px, or a padding cell whose
+ * leading half is at or before px - 1 (i.e. the split runs across px).
+ */
+static void
+grid_view_clear_split(struct grid *gd, u_int px, u_int py, u_int bg)
+{
+	struct grid_cell	gc;
+
+	if (px == 0 || px >= gd->sx)
+		return;
+	grid_get_cell(gd, px, py, &gc);
+	if (gc.flags & GRID_FLAG_PADDING) {
+		/* Padding whose lead is to the left of the boundary. */
+		grid_clear(gd, px - 1, py, 2, 1, bg);
+		return;
+	}
+	grid_get_cell(gd, px - 1, py, &gc);
+	if (gc.data.width > 1) {
+		/* Wide lead whose padding is to the right of the boundary. */
+		grid_clear(gd, px - 1, py, 2, 1, bg);
+	}
+}
+
+/*
+ * Blank a wide-character lead left dangling against a right margin: its cell is
+ * at rx - 1 and its padding would have fallen at rx, outside the margin, so
+ * only the lead is cleared (rx itself holds protected out-of-margin content).
+ */
+static void
+grid_view_clear_margin_lead(struct grid *gd, u_int rx, u_int py, u_int bg)
+{
+	struct grid_cell	gc;
+
+	if (rx == 0)
+		return;
+	grid_get_cell(gd, rx - 1, py, &gc);
+	if (gc.data.width > 1)
+		grid_clear(gd, rx - 1, py, 1, 1, bg);
+}
+
+/*
+ * Blank a wide-character orphan exposed at a shift point (px): either a padding
+ * cell whose lead was consumed by the shift (clear px), or a lead at px - 1
+ * whose padding was overwritten (clear px - 1, but never left of the left
+ * margin so out-of-margin content is preserved). Both conditions are checked
+ * independently because a single delete can orphan a padding half of one
+ * character and the lead half of another.
+ *
+ * A wide character straddling a margin keeps its out-of-margin half (a lead at
+ * left - 1 or padding at the right margin) as a dangling half-cell; this
+ * matches plain DCH, which does no wide-character fixup, and self-heals on the
+ * next overwrite.
+ */
+static void
+grid_view_clear_shift_point(struct grid *gd, u_int px, u_int left, u_int py,
+    u_int bg)
+{
+	struct grid_cell	gc;
+
+	if (px >= gd->sx)
+		return;
+	grid_get_cell(gd, px, py, &gc);
+	if (gc.flags & GRID_FLAG_PADDING)
+		grid_clear(gd, px, py, 1, 1, bg);
+	if (px > left) {
+		grid_get_cell(gd, px - 1, py, &gc);
+		if (gc.data.width > 1)
+			grid_clear(gd, px - 1, py, 1, 1, bg);
+	}
+}
+
+/*
+ * Insert characters, bounded on the right by a margin. Cells from px to the
+ * right margin shift right by nx; cells that would move past the margin are
+ * dropped rather than pushed off the screen.
+ */
+void
+grid_view_insert_cells_right(struct grid *gd, u_int px, u_int py, u_int nx,
+    u_int right, u_int bg)
+{
+	u_int	rx;
+
+	px = grid_view_x(gd, px);
+	py = grid_view_y(gd, py);
+	rx = grid_view_x(gd, right) + 1;	/* one past the right margin */
+
+	if (px >= rx)
+		return;
+	if (nx > rx - px)
+		nx = rx - px;
+	if (px + nx >= rx)
+		grid_clear(gd, px, py, rx - px, 1, bg);
+	else
+		grid_move_cells(gd, px + nx, px, py, rx - px - nx, bg);
+	/* Clear the gap opened at the cursor. */
+	grid_clear(gd, px, py, nx, 1, bg);
+	/*
+	 * The shift can leave a wide character split at the end of the moved
+	 * run or dangling against the right margin; blank either orphan.
+	 */
+	grid_view_clear_split(gd, px + nx, py, bg);
+	grid_view_clear_margin_lead(gd, rx, py, bg);
+}
+
 /* Delete characters. */
 void
 grid_view_delete_cells(struct grid *gd, u_int px, u_int py, u_int nx, u_int bg)
@@ -304,6 +455,38 @@ grid_view_delete_cells(struct grid *gd, u_int px, u_int py, u_int nx, u_int bg)
 	grid_clear(gd, sx - nx, py, nx, 1, bg);
 }
 
+/*
+ * Delete characters, bounded on the right by a margin. Cells from px+nx to the
+ * right margin shift left by nx; the nx cells that open up against the margin
+ * are cleared.
+ */
+void
+grid_view_delete_cells_right(struct grid *gd, u_int px, u_int py, u_int nx,
+    u_int left, u_int right, u_int bg)
+{
+	u_int	lx, rx;
+
+	px = grid_view_x(gd, px);
+	py = grid_view_y(gd, py);
+	lx = grid_view_x(gd, left);
+	rx = grid_view_x(gd, right) + 1;	/* one past the right margin */
+
+	if (px >= rx)
+		return;
+	if (nx > rx - px)
+		nx = rx - px;
+	grid_move_cells(gd, px, px + nx, py, rx - px - nx, bg);
+	grid_clear(gd, rx - nx, py, nx, 1, bg);
+	/*
+	 * The shift can leave a wide character orphan at the deletion point (a
+	 * dangling lead or shifted-in padding) or at the boundary of the
+	 * cleared region; blank either without disturbing content outside the
+	 * left margin.
+	 */
+	grid_view_clear_shift_point(gd, px, lx, py, bg);
+	grid_view_clear_shift_point(gd, rx - nx, lx, py, bg);
+}
+
 /* Convert cells into a string. */
 char *
 grid_view_string_cells(struct grid *gd, u_int px, u_int py, u_int nx)
diff --git a/input.c b/input.c
index b05dfb1d..322e9ff2 100644
--- a/input.c
+++ b/input.c
@@ -1377,7 +1377,7 @@ input_c0_dispatch(struct input_ctx *ictx)
 	struct window_pane	*wp = ictx->wp;
 	struct screen		*s = sctx->s;
 	struct grid_cell	 gc, first_gc;
-	u_int			 cx, line;
+	u_int			 cx, line, tabstop;
 	u_int			 width;
 	int			 has_content = 0;
 
@@ -1398,9 +1398,16 @@ input_c0_dispatch(struct input_ctx *ictx)
 		screen_write_backspace(sctx);
 		break;
 	case '\011':	/* HT */
-		/* Don't tab beyond the end of the line. */
+		/*
+		 * Don't tab beyond the end of the line, or beyond the right
+		 * margin when left-right margin mode is active.
+		 */
 		cx = s->cx;
-		if (cx >= screen_size_x(s) - 1)
+		if (s->mode & MODE_LEFT_RIGHT_MARGIN)
+			tabstop = s->rright;
+		else
+			tabstop = screen_size_x(s) - 1;
+		if (cx >= tabstop)
 			break;
 
 		/* Find the next tab point, or use the last column if none. */
@@ -1417,7 +1424,7 @@ input_c0_dispatch(struct input_ctx *ictx)
 			cx++;
 			if (bit_test(s->tabs, cx))
 				break;
-		} while (cx < screen_size_x(s) - 1);
+		} while (cx < tabstop);
 
 		width = cx - s->cx;
 		if (has_content || width > sizeof gc.data.data)
@@ -1543,7 +1550,7 @@ input_csi_execute(struct input_ctx *ictx, enum input_csi_type type)
 	struct options			*oo;
 	const char			*clip;
 	int				 i, n, m, ek, set, p;
-	u_int				 cx, sx = screen_size_x(s);
+	u_int				 cx, cbtfloor, sx = screen_size_x(s);
 	u_int				 bg = ictx->cell.cell.bg;
 	int64_t				 v;
 
@@ -1553,13 +1560,21 @@ input_csi_execute(struct input_ctx *ictx, enum input_csi_type type)
 		cx = s->cx;
 		if (cx > screen_size_x(s) - 1)
 			cx = screen_size_x(s) - 1;
+		/*
+		 * Do not tab back past the left margin when left-right margin
+		 * mode is active and the cursor starts at or after it.
+		 */
+		if ((s->mode & MODE_LEFT_RIGHT_MARGIN) && cx >= s->rleft)
+			cbtfloor = s->rleft;
+		else
+			cbtfloor = 0;
 		n = input_get(ictx, 0, 1, 1);
 		if (n == -1)
 			break;
-		while (cx > 0 && n-- > 0) {
+		while (cx > cbtfloor && n-- > 0) {
 			do
 				cx--;
-			while (cx > 0 && !bit_test(s->tabs, cx));
+			while (cx > cbtfloor && !bit_test(s->tabs, cx));
 		}
 		s->cx = cx;
 		break;
@@ -1754,6 +1769,9 @@ input_csi_execute(struct input_ctx *ictx, enum input_csi_type type)
 		case 25:	/* DECTCEM */
 			n = (s->mode & MODE_CURSOR) ? 1 : 2;
 			break;
+		case 69:	/* DECLRMM: left/right margin mode */
+			n = (s->mode & MODE_LEFT_RIGHT_MARGIN) ? 1 : 2;
+			break;
 		case 47:
 		case 1047:
 		case 1049:	/* alternate screen */
@@ -1783,9 +1801,15 @@ input_csi_execute(struct input_ctx *ictx, enum input_csi_type type)
 		case 2026:	/* synchronized output */
 			n = (s->mode & MODE_SYNC) ? 1 : 2;
 			break;
+		case 2027:	/* grapheme cluster processing */
+			n = (s->mode & MODE_GRAPHEME_CLUSTERS) ? 1 : 2;
+			break;
 		case 2031:	/* theme update notifications */
 			n = (s->mode & MODE_THEME_UPDATES) ? 1 : 2;
 			break;
+		case 2048:	/* in-band resize reports */
+			n = (s->mode & MODE_RESIZE_REPORT) ? 1 : 2;
+			break;
 		default:
 			n = 0;
 			break;
@@ -1903,7 +1927,19 @@ input_csi_execute(struct input_ctx *ictx, enum input_csi_type type)
 		input_csi_dispatch_rm_private(ictx);
 		break;
 	case INPUT_CSI_SCP:
-		input_save_state(ictx);
+		/*
+		 * CSI s is DECSLRM (set left and right margins) when the
+		 * left-right margin mode (DECLRMM, ?69) is enabled and SCP
+		 * (save cursor) otherwise. xterm disambiguates purely on the
+		 * mode, never on the number of parameters.
+		 */
+		if (s->mode & MODE_LEFT_RIGHT_MARGIN) {
+			n = input_get(ictx, 0, 1, 1);
+			m = input_get(ictx, 1, 1, screen_size_x(s));
+			if (n != -1 && m != -1)
+				screen_write_setmargins(sctx, n - 1, m - 1);
+		} else
+			input_save_state(ictx);
 		break;
 	case INPUT_CSI_SGR:
 		input_csi_dispatch_sgr(ictx);
@@ -2125,6 +2161,7 @@ static void
 input_csi_dispatch_rm_private(struct input_ctx *ictx)
 {
 	struct screen_write_ctx	*sctx = &ictx->ctx;
+	struct screen		*s = sctx->s;
 	struct grid_cell	*gc = &ictx->cell.cell;
 	u_int			 i;
 
@@ -2136,6 +2173,7 @@ input_csi_dispatch_rm_private(struct input_ctx *ictx)
 			screen_write_mode_clear(sctx, MODE_KCURSOR);
 			break;
 		case 3:		/* DECCOLM */
+			screen_write_setmargins(sctx, 0, screen_size_x(s) - 1);
 			screen_write_cursormove(sctx, 0, 0, 1);
 			screen_write_clearscreen(sctx, gc->bg);
 			break;
@@ -2153,6 +2191,15 @@ input_csi_dispatch_rm_private(struct input_ctx *ictx)
 		case 25:	/* TCEM */
 			screen_write_mode_clear(sctx, MODE_CURSOR);
 			break;
+		case 69:	/* DECLRMM: left/right margin mode */
+			screen_write_mode_clear(sctx, MODE_LEFT_RIGHT_MARGIN);
+			/*
+			 * Resetting the mode also resets the margins, but unlike
+			 * DECSLRM it must not move the cursor.
+			 */
+			s->rleft = 0;
+			s->rright = screen_size_x(s) - 1;
+			break;
 		case 1000:
 		case 1001:
 		case 1002:
@@ -2181,6 +2228,12 @@ input_csi_dispatch_rm_private(struct input_ctx *ictx)
 		case 2026:
 			screen_write_end_sync(sctx);
 			break;
+		case 2027:
+			screen_write_mode_clear(sctx, MODE_GRAPHEME_CLUSTERS);
+			break;
+		case 2048:
+			screen_write_mode_clear(sctx, MODE_RESIZE_REPORT);
+			break;
 		case 2031:
 			screen_write_mode_clear(sctx, MODE_THEME_UPDATES);
 			if (ictx->wp != NULL)
@@ -2222,6 +2275,7 @@ static void
 input_csi_dispatch_sm_private(struct input_ctx *ictx)
 {
 	struct screen_write_ctx	*sctx = &ictx->ctx;
+	struct screen		*s = sctx->s;
 	struct window_pane	*wp = ictx->wp;
 	struct grid_cell	*gc = &ictx->cell.cell;
 	u_int			 i;
@@ -2234,6 +2288,7 @@ input_csi_dispatch_sm_private(struct input_ctx *ictx)
 			screen_write_mode_set(sctx, MODE_KCURSOR);
 			break;
 		case 3:		/* DECCOLM */
+			screen_write_setmargins(sctx, 0, screen_size_x(s) - 1);
 			screen_write_cursormove(sctx, 0, 0, 1);
 			screen_write_clearscreen(sctx, ictx->cell.cell.bg);
 			break;
@@ -2251,6 +2306,9 @@ input_csi_dispatch_sm_private(struct input_ctx *ictx)
 		case 25:	/* TCEM */
 			screen_write_mode_set(sctx, MODE_CURSOR);
 			break;
+		case 69:	/* DECLRMM: left/right margin mode */
+			screen_write_mode_set(sctx, MODE_LEFT_RIGHT_MARGIN);
+			break;
 		case 1000:
 			screen_write_mode_clear(sctx, ALL_MOUSE_MODES);
 			screen_write_mode_set(sctx, MODE_MOUSE_STANDARD);
@@ -2292,6 +2350,14 @@ input_csi_dispatch_sm_private(struct input_ctx *ictx)
 		case 2026:
 			screen_write_start_sync(wp);
 			break;
+		case 2027:
+			screen_write_mode_set(sctx, MODE_GRAPHEME_CLUSTERS);
+			break;
+		case 2048:
+			screen_write_mode_set(sctx, MODE_RESIZE_REPORT);
+			if (wp != NULL)
+				window_pane_send_resize_report(wp, wp->sx, wp->sy);
+			break;
 		default:
 			log_debug("%s: unknown '%c'", __func__, ictx->ch);
 			break;
diff --git a/options-table.c b/options-table.c
index 20e26bf8..fa579061 100644
--- a/options-table.c
+++ b/options-table.c
@@ -455,6 +455,7 @@ const struct options_table_entry options_table[] = {
 	{ .name = "escape-time",
 	  .type = OPTIONS_TABLE_NUMBER,
 	  .scope = OPTIONS_TABLE_SERVER,
+	  .flags = OPTIONS_TABLE_IS_TIME,
 	  .minimum = 0,
 	  .maximum = INT_MAX,
 	  .default_num = 10,
@@ -552,6 +553,26 @@ const struct options_table_entry options_table[] = {
 	},
 #endif
 
+	{ .name = "kitty-oob",
+	  .type = OPTIONS_TABLE_FLAG,
+	  .scope = OPTIONS_TABLE_SERVER,
+	  .default_num = 1,
+	  .text = "Whether to use kitty's out-of-band bulk channel for client "
+		  "tty output when the attaching client offers one "
+		  "(KITTY_TUI_OOB_FD). Kill switch; the channel itself is "
+		  "opt-in on the kitty side."
+	},
+
+	{ .name = "kitty-oob-pane",
+	  .type = OPTIONS_TABLE_FLAG,
+	  .scope = OPTIONS_TABLE_SERVER,
+	  .default_num = 1,
+	  .text = "Whether to offer new panes an out-of-band bulk channel "
+		  "(TMUX_TUI_OOB_FD) that cooperating programs may use "
+		  "instead of the pane tty for bulk output. Independent of "
+		  "kitty-oob so each hop can be toggled alone."
+	},
+
 	{ .name = "input-buffer-size",
 	  .type = OPTIONS_TABLE_NUMBER,
 	  .scope = OPTIONS_TABLE_SERVER,
@@ -609,6 +630,7 @@ const struct options_table_entry options_table[] = {
 	{ .name = "prefix-timeout",
 	  .type = OPTIONS_TABLE_NUMBER,
 	  .scope = OPTIONS_TABLE_SERVER,
+	  .flags = OPTIONS_TABLE_IS_TIME,
 	  .minimum = 0,
 	  .maximum = INT_MAX,
 	  .default_num = 0,
@@ -866,6 +888,7 @@ const struct options_table_entry options_table[] = {
 	{ .name = "assume-paste-time",
 	  .type = OPTIONS_TABLE_NUMBER,
 	  .scope = OPTIONS_TABLE_SESSION,
+	  .flags = OPTIONS_TABLE_IS_TIME,
 	  .minimum = 0,
 	  .maximum = INT_MAX,
 	  .default_num = 1,
@@ -935,6 +958,7 @@ const struct options_table_entry options_table[] = {
 	{ .name = "display-time",
 	  .type = OPTIONS_TABLE_NUMBER,
 	  .scope = OPTIONS_TABLE_SESSION,
+	  .flags = OPTIONS_TABLE_IS_TIME,
 	  .minimum = 0,
 	  .maximum = INT_MAX,
 	  .default_num = 750,
@@ -964,6 +988,7 @@ const struct options_table_entry options_table[] = {
 	{ .name = "initial-repeat-time",
 	  .type = OPTIONS_TABLE_NUMBER,
 	  .scope = OPTIONS_TABLE_SESSION,
+	  .flags = OPTIONS_TABLE_IS_TIME,
 	  .minimum = 0,
 	  .maximum = 2000000,
 	  .default_num = 0,
@@ -984,11 +1009,13 @@ const struct options_table_entry options_table[] = {
 	{ .name = "lock-after-time",
 	  .type = OPTIONS_TABLE_NUMBER,
 	  .scope = OPTIONS_TABLE_SESSION,
+	  .flags = OPTIONS_TABLE_IS_TIME,
 	  .minimum = 0,
 	  .maximum = INT_MAX,
 	  .default_num = 0,
 	  .unit = "seconds",
-	  .text = "Time after which a client is locked if not used."
+	  .text = "Time after which a client is locked if not used. A value "
+		  "without a unit is in seconds. Zero means never."
 	},
 
 	{ .name = "lock-command",
@@ -1077,6 +1104,7 @@ const struct options_table_entry options_table[] = {
 	{ .name = "repeat-time",
 	  .type = OPTIONS_TABLE_NUMBER,
 	  .scope = OPTIONS_TABLE_SESSION,
+	  .flags = OPTIONS_TABLE_IS_TIME,
 	  .minimum = 0,
 	  .maximum = 2000000,
 	  .default_num = 500,
@@ -1180,11 +1208,14 @@ const struct options_table_entry options_table[] = {
 	{ .name = "status-interval",
 	  .type = OPTIONS_TABLE_NUMBER,
 	  .scope = OPTIONS_TABLE_SESSION,
+	  .flags = OPTIONS_TABLE_IS_TIME,
 	  .minimum = 0,
 	  .maximum = INT_MAX,
-	  .default_num = 15,
+	  .default_num = 15000,
 	  .unit = "seconds",
-	  .text = "Number of seconds between status line updates."
+	  .text = "Time between status line updates. A value without a unit "
+		  "is in seconds, so '500ms' is needed to update more than "
+		  "once a second. Zero means never."
 	},
 
 	{ .name = "status-justify",
@@ -1510,6 +1541,7 @@ const struct options_table_entry options_table[] = {
 	{ .name = "display-panes-time",
 	  .type = OPTIONS_TABLE_NUMBER,
 	  .scope = OPTIONS_TABLE_WINDOW,
+	  .flags = OPTIONS_TABLE_IS_TIME,
 	  .minimum = 1,
 	  .maximum = INT_MAX,
 	  .default_num = 1000,
@@ -1821,6 +1853,7 @@ const struct options_table_entry options_table[] = {
 	{ .name = "pane-scrollbars-timeout",
 	  .type = OPTIONS_TABLE_NUMBER,
 	  .scope = OPTIONS_TABLE_WINDOW,
+	  .flags = OPTIONS_TABLE_IS_TIME,
 	  .minimum = 0,
 	  .maximum = INT_MAX,
 	  .default_num = 500,
diff --git a/options.c b/options.c
index b3f110fb..3a4d551b 100644
--- a/options.c
+++ b/options.c
@@ -184,6 +184,135 @@ options_value_free(struct options_entry *o, union options_value *ov)
 		cmd_list_free(ov->cmdlist);
 }
 
+/*
+ * Time options are stored in milliseconds. A value written without a unit is
+ * in the unit named by the table entry, so options which have always been
+ * documented in seconds keep working with existing configuration.
+ */
+static const struct {
+	const char	*name;
+	long long	 scale;
+} options_time_units[] = {
+	{ "ms", 1 },
+	{ "millisecond", 1 },
+	{ "milliseconds", 1 },
+	{ "s", 1000 },
+	{ "second", 1000 },
+	{ "seconds", 1000 },
+	{ "m", 60 * 1000LL },
+	{ "minute", 60 * 1000LL },
+	{ "minutes", 60 * 1000LL },
+	{ "h", 3600 * 1000LL },
+	{ "hour", 3600 * 1000LL },
+	{ "hours", 3600 * 1000LL }
+};
+
+/* Look up a time unit, returning zero if it is not known. */
+static long long
+options_time_lookup(const char *unit)
+{
+	u_int	i;
+
+	for (i = 0; i < nitems(options_time_units); i++) {
+		if (strcasecmp(options_time_units[i].name, unit) == 0)
+			return (options_time_units[i].scale);
+	}
+	return (0);
+}
+
+/* Milliseconds in the unit a time option is written in by default. */
+static long long
+options_time_default_scale(const struct options_table_entry *oe)
+{
+	long long	scale;
+
+	if (oe->unit == NULL || (scale = options_time_lookup(oe->unit)) == 0)
+		return (1);
+	return (scale);
+}
+
+/*
+ * Convert a time option to a string. The default unit is used if the value can
+ * be given exactly in it, otherwise the value is written in milliseconds.
+ */
+static char *
+options_time_to_string(const struct options_table_entry *oe, long long number)
+{
+	long long	 scale;
+	char		*s;
+
+	scale = options_time_default_scale(oe);
+	if (scale != 1 && number % scale != 0)
+		xasprintf(&s, "%lldms", number);
+	else
+		xasprintf(&s, "%lld", number / scale);
+	return (s);
+}
+
+/* Convert a string with an optional unit suffix to a time in milliseconds. */
+static int
+options_time_from_string(const struct options_table_entry *oe,
+    const char *value, long long *number, char **cause)
+{
+	const char	*errstr, *cp = value, *suffix;
+	char		*digits;
+	long long	 n, scale;
+
+	while (*cp == ' ' || *cp == '\t')
+		cp++;
+	suffix = cp + strspn(cp, "+-0123456789");
+	if (suffix == cp) {
+		xasprintf(cause, "value is invalid: %s", value);
+		return (-1);
+	}
+	digits = xstrndup(cp, suffix - cp);
+
+	while (*suffix == ' ' || *suffix == '\t')
+		suffix++;
+	if (*suffix == '\0')
+		scale = options_time_default_scale(oe);
+	else if ((scale = options_time_lookup(suffix)) == 0) {
+		xasprintf(cause, "unknown time unit: %s", suffix);
+		free(digits);
+		return (-1);
+	}
+
+	/* Bound the number before scaling so the multiplication cannot wrap. */
+	n = strtonum(digits, 0, oe->maximum / scale, &errstr);
+	free(digits);
+	if (errstr != NULL) {
+		xasprintf(cause, "value is %s: %s", errstr, value);
+		return (-1);
+	}
+	n *= scale;
+	if (n < (long long)oe->minimum) {
+		xasprintf(cause, "value is too small: %s", value);
+		return (-1);
+	}
+
+	*number = n;
+	return (0);
+}
+
+/*
+ * Get the unit to show after an option value, or NULL if the value already
+ * says what unit it is in.
+ */
+const char *
+options_value_unit(const struct options_table_entry *oe, const char *value)
+{
+	if (oe == NULL || oe->unit == NULL)
+		return (NULL);
+	if (oe->flags & OPTIONS_TABLE_IS_TIME) {
+		if (value == NULL)
+			return (NULL);
+		value += strspn(value, " \t+-0123456789");
+		if (*value != '\0')
+			return (NULL);
+	}
+	return (oe->unit);
+}
+
 static char *
 options_value_to_string(struct options_entry *o, union options_value *ov,
     int numeric)
@@ -195,7 +324,11 @@ options_value_to_string(struct options_entry *o, union options_value *ov,
 	if (OPTIONS_IS_NUMBER(o)) {
 		switch (o->tableentry->type) {
 		case OPTIONS_TABLE_NUMBER:
-			xasprintf(&s, "%lld", ov->number);
+			if (o->tableentry->flags & OPTIONS_TABLE_IS_TIME)
+				s = options_time_to_string(o->tableentry,
+				    ov->number);
+			else
+				xasprintf(&s, "%lld", ov->number);
 			break;
 		case OPTIONS_TABLE_KEY:
 			s = xstrdup(key_string_lookup_key(ov->number, 0));
@@ -366,7 +499,10 @@ options_default_to_string(const struct options_table_entry *oe)
 		s = xstrdup(oe->default_str);
 		break;
 	case OPTIONS_TABLE_NUMBER:
-		xasprintf(&s, "%lld", oe->default_num);
+		if (oe->flags & OPTIONS_TABLE_IS_TIME)
+			s = options_time_to_string(oe, oe->default_num);
+		else
+			xasprintf(&s, "%lld", oe->default_num);
 		break;
 	case OPTIONS_TABLE_KEY:
 		s = xstrdup(key_string_lookup_key(oe->default_num, 0));
@@ -1320,10 +1456,18 @@ options_from_string(struct options *oo, const struct options_table_entry *oe,
 		free(old);
 		return (0);
 	case OPTIONS_TABLE_NUMBER:
-		number = strtonum(value, oe->minimum, oe->maximum, &errstr);
-		if (errstr != NULL) {
-			xasprintf(cause, "value is %s: %s", errstr, value);
-			return (-1);
+		if (oe->flags & OPTIONS_TABLE_IS_TIME) {
+			if (options_time_from_string(oe, value, &number,
+			    cause) != 0)
+				return (-1);
+		} else {
+			number = strtonum(value, oe->minimum, oe->maximum,
+			    &errstr);
+			if (errstr != NULL) {
+				xasprintf(cause, "value is %s: %s", errstr,
+				    value);
+				return (-1);
+			}
 		}
 		options_set_number(oo, name, number);
 		return (0);
diff --git a/regress/grapheme-cluster-mode.result b/regress/grapheme-cluster-mode.result
new file mode 100644
index 00000000..c922e62b
--- /dev/null
+++ b/regress/grapheme-cluster-mode.result
@@ -0,0 +1,6 @@
+A^[[?2027;2$y
+B^[[?2027;1$y
+C^[[?2027;2$y
+D^[[?2027;2$y
+E^[[1;2R
+F^[[1;3R
diff --git a/regress/grapheme-cluster-mode.sh b/regress/grapheme-cluster-mode.sh
new file mode 100644
index 00000000..b7989c4b
--- /dev/null
+++ b/regress/grapheme-cluster-mode.sh
@@ -0,0 +1,59 @@
+#!/bin/sh
+
+# Test DECSET 2027 (grapheme cluster processing): DECRQM reporting, reset on
+# RIS and VS16 forcing the previous character wide while the mode is set.
+# Only behaviour independent of utf8proc is asserted so the result is the
+# same whether or not tmux is built with it.
+
+PATH=/bin:/usr/bin
+TERM=screen
+
+[ -z "$TEST_TMUX" ] && TEST_TMUX=$(readlink -f ../tmux)
+TMUX="$TEST_TMUX -Ltest2027$$ -f/dev/null"
+$TMUX kill-server 2>/dev/null
+
+SCRIPT=$(mktemp)
+OUT=$(mktemp)
+trap "rm -f $SCRIPT $OUT" 0 1 15
+
+cat >$SCRIPT <<'EOF'
+OUT="$1"
+stty raw -echo min 0 time 10
+q() {
+	printf '\033[?2027$p'
+	printf '%s%s\n' "$1" "$(dd bs=64 count=1 2>/dev/null)" | cat -v >>"$OUT"
+}
+c() {
+	printf '\033[6n'
+	printf '%s%s\n' "$1" "$(dd bs=64 count=1 2>/dev/null)" | cat -v >>"$OUT"
+}
+q A
+printf '\033[?2027h'
+q B
+printf '\033[?2027l'
+q C
+printf '\033[?2027h'
+printf '\033c'
+q D
+printf '\033[?2027l'
+printf '\r\033[K\342\235\244\357\270\217'
+c E
+printf '\033[?2027h'
+printf '\r\033[K\342\235\244\357\270\217'
+c F
+EOF
+
+$TMUX new -d 'sleep 60' || exit 1
+$TMUX set -g variation-selector-always-wide off
+$TMUX neww -d "sh $SCRIPT $OUT"
+
+n=0
+while [ "$(wc -l <$OUT)" -lt 6 ] && [ $n -lt 15 ]; do
+	sleep 1
+	n=$((n + 1))
+done
+$TMUX kill-server 2>/dev/null
+
+cmp $OUT grapheme-cluster-mode.result || exit 1
+
+exit 0
diff --git a/regress/margins-mode.sh b/regress/margins-mode.sh
new file mode 100644
index 00000000..43b86e0b
--- /dev/null
+++ b/regress/margins-mode.sh
@@ -0,0 +1,337 @@
+#!/bin/sh
+
+# Test DECLRMM (private mode ?69) and DECSLRM (CSI Pl;Pr s) left/right
+# margins, plus the CSI s SCP/DECSLRM disambiguation.
+#
+# DECRQM (ESC[?69$p) should elicit DECRPM (ESC[?69;Ps$y) where Ps=1 when
+# MODE_LEFT_RIGHT_MARGIN is active and Ps=2 when reset. When ?69 is reset,
+# CSI s is SCP (save cursor); when ?69 is set, CSI Pl;Pr s sets margins.
+
+PATH=/bin:/usr/bin
+TERM=screen
+
+[ -z "$TEST_TMUX" ] && TEST_TMUX=$(readlink -f ../tmux)
+TMUX="$TEST_TMUX -Ltest69A$$ -f/dev/null"
+$TMUX kill-server 2>/dev/null
+sleep 1
+
+TMP=$(mktemp)
+trap "rm -f $TMP; $TMUX kill-server 2>/dev/null" 0 1 15
+
+$TMUX -f/dev/null new -d -x80 -y24 || exit 1
+sleep 1
+
+$TMUX set -g remain-on-exit on
+
+exit_status=0
+
+# query_decrpm <outfile> <mode> [setup_seq] <count>
+query_decrpm() {
+	_outfile=$1
+	_mode=$2
+	_setup=$3
+	_n=$4
+
+	$TMUX respawnw -k -t:0 -- sh -c "
+		exec 2>/dev/null
+		stty raw -echo
+		${_setup:+printf '$_setup'; sleep 0.2}
+		printf '\033[%s\$p' "$_mode"
+		dd bs=1 count=$_n 2>/dev/null | cat -v > $_outfile
+		sleep 0.2
+	" || exit 1
+	sleep 2
+}
+
+check() {
+	_label=$1
+	_expected=$2
+	_actual=$(cat "$TMP")
+	if [ "$_actual" = "$_expected" ]; then
+		[ -n "$VERBOSE" ] && echo "[PASS] $_label -> $_actual"
+	else
+		echo "[FAIL] $_label: expected '$_expected', got '$_actual'"
+		exit_status=1
+	fi
+}
+
+# The DECRPM reply "ESC[?69;Ps$y" is 9 bytes.
+# ------------------------------------------------------------------
+# Test 1: mode 69 reset by default (Ps=2)
+# ------------------------------------------------------------------
+query_decrpm "$TMP" "?69" '' 9
+check "DECRQM 69 (default/reset)" '^[[?69;2$y'
+
+# ------------------------------------------------------------------
+# Test 2: DECSET ?69, then query (expect Ps=1)
+# ------------------------------------------------------------------
+query_decrpm "$TMP" "?69" '\033[?69h' 9
+check "DECRQM 69 (set)" '^[[?69;1$y'
+
+# ------------------------------------------------------------------
+# Test 3: DECRST ?69, then query (expect Ps=2)
+# ------------------------------------------------------------------
+query_decrpm "$TMP" "?69" '\033[?69l' 9
+check "DECRQM 69 (reset)" '^[[?69;2$y'
+
+# ------------------------------------------------------------------
+# Test 4: SCP preserved when ?69 clear. Save cursor at row1 col6, move to
+# row1 col1, restore, then DSR 6n reports the restored position (1;6).
+# ------------------------------------------------------------------
+$TMUX respawnw -k -t:0 -- sh -c "
+	exec 2>/dev/null
+	stty raw -echo
+	printf '\033[1;6H\0337\033[1;1H\0338\033[6n'
+	dd bs=1 count=6 2>/dev/null | cat -v > $TMP
+	sleep 0.2
+" || exit 1
+sleep 2
+check "SCP preserved (mode clear)" '^[[1;6R'
+
+# ------------------------------------------------------------------
+# Test 5: DECSLRM active still leaves DECRQM ?69 set; bare CSI s (margin
+# reset) and CSI Pl;Pr s must not disturb the mode bit.
+# ------------------------------------------------------------------
+query_decrpm "$TMP" "?69" '\033[?69h\033[5;20s\033[s' 9
+check "DECRQM 69 (set, after DECSLRM + bare s)" '^[[?69;1$y'
+
+# check_capture <label> <printf-seq> <awk-condition-desc> <expected-line-2>
+# Runs a pane that emits the sequence, captures the top rows, and compares a
+# specific captured row (0-indexed) to an expected string.
+capture_row() {
+	_label=$1; _seq=$2; _row=$3; _expected=$4
+	# Keep the pane alive while capturing; a pane that exits clears its
+	# screen before capture-pane can read it.
+	$TMUX respawnw -k -t:0 -- sh -c "
+		exec 2>/dev/null
+		stty raw -echo
+		printf '$_seq'
+		sleep 10
+	" || exit 1
+	sleep 1.5
+	_actual=$($TMUX capturep -p -t:0 | sed -n "$((_row + 1))p")
+	if [ "$_actual" = "$_expected" ]; then
+		[ -n "$VERBOSE" ] && echo "[PASS] $_label -> '$_actual'"
+	else
+		echo "[FAIL] $_label: expected '$_expected', got '$_actual'"
+		exit_status=1
+	fi
+}
+
+# ------------------------------------------------------------------
+# Test 6: autowrap to left margin. Margins columns 3..8 (1-based), cursor to
+# the left margin, print 10 letters. With wrapping they occupy [3..8] on row
+# 1 then wrap to [3..8] on row 2 (col 1-2 stay blank).
+#   ESC[2J clear, ESC[H home, ESC[?69h, ESC[3;8s margins, ESC[1;3H to (r1,c3)
+# Row 0 should be "  ABCDEF" (2 leading spaces, then 6 chars to col 8).
+# ------------------------------------------------------------------
+capture_row "wrap within margins (row0)" \
+	'\033[2J\033[H\033[?69h\033[3;8s\033[1;3HABCDEFGHIJ' \
+	0 '  ABCDEF'
+
+# Row 1 should be "  GHIJ" (wrapped remainder starting at left margin col 3).
+capture_row "wrap within margins (row1)" \
+	'\033[2J\033[H\033[?69h\033[3;8s\033[1;3HABCDEFGHIJ' \
+	1 '  GHIJ'
+
+# ------------------------------------------------------------------
+# Test 7: carriage return returns to the left margin. After setting margins
+# 3..8 and printing from col 3, a CR then 'Z' overwrites the left margin cell.
+#   Print ABC (cols 3,4,5), CR, Z -> col 3 becomes Z: "  ZBC"
+# ------------------------------------------------------------------
+capture_row "CR to left margin" \
+	'\033[2J\033[H\033[?69h\033[3;8s\033[1;3HABC\rZ' \
+	0 '  ZBC'
+
+# ------------------------------------------------------------------
+# Test 8: bounded editing operations. Margins are columns 3..8 (1-based),
+# i.e. left margin index 2 and right margin index 7. Each op must leave the
+# columns OUTSIDE [3..8] untouched while the inside scrolls or shifts.
+#
+# Shared fill (before enabling margins so the outer columns are painted):
+#   row1 aaaaaaaaaaaa, row2 bbbbbbbbbbbb, row3 cccccccccccc, row4 dddddddddddd
+# Then ESC[?69h ESC[3;8s enables margins 3..8.
+# ------------------------------------------------------------------
+FILL='\033[2J\033[Haaaaaaaaaaaa\r\nbbbbbbbbbbbb\r\ncccccccccccc\r\ndddddddddddd\033[?69h\033[3;8s'
+
+# DL 1 at row2 col3: the sub-rectangle [row2..bottom]x[cols3..8] scrolls up.
+# Row2 outer columns "bb....bbbb" stay; inner becomes row3's inner "cccccc".
+capture_row "DL within margins keeps outer (row1)" \
+	"$FILL"'\033[2;3H\033[M' 0 'aaaaaaaaaaaa'
+capture_row "DL within margins scrolls inner (row2)" \
+	"$FILL"'\033[2;3H\033[M' 1 'bbccccccbbbb'
+capture_row "DL within margins pads bottom row inner" \
+	"$FILL"'\033[2;3H\033[M' 2 'ccddddddcccc'
+
+# IL 1 at row2 col3: the sub-rectangle scrolls down; row2 inner is blanked,
+# outer columns untouched.
+capture_row "IL within margins blanks inner (row2)" \
+	"$FILL"'\033[2;3H\033[L' 1 'bb      bbbb'
+capture_row "IL within margins shifts inner down (row3)" \
+	"$FILL"'\033[2;3H\033[L' 2 'ccbbbbbbcccc'
+
+# IL at row2 col1 (col1 is OUTSIDE the margins) must be a complete no-op.
+capture_row "IL outside margins is a no-op (row2)" \
+	"$FILL"'\033[2;1H\033[L' 1 'bbbbbbbbbbbb'
+
+# ICH 3 at row1 col4 confined by the right margin: "ABCDEF" occupies cols
+# 3..8; inserting 3 blanks at col4 keeps 'A' at col3, pushes 'BC' to cols
+# 7..8, and drops "DEF" past the right margin.
+capture_row "ICH bounded by right margin" \
+	'\033[2J\033[H\033[?69h\033[3;8s\033[1;3HABCDEF\033[1;4H\033[3@' \
+	0 '  A   BC'
+
+# DCH 2 at row1 col4 confined by the right margin: deleting 'BC' pulls "DEF"
+# left, leaving "ADEF" at cols 3..6 and blanking cols 7..8.
+capture_row "DCH bounded by right margin" \
+	'\033[2J\033[H\033[?69h\033[3;8s\033[1;3HABCDEF\033[1;4H\033[2P' \
+	0 '  ADEF'
+
+# cursor_after <label> <printf-seq> <expected-cursor_x>
+# Runs a pane, then reports the pane cursor X (0-based) via display -p.
+cursor_after() {
+	_label=$1; _seq=$2; _expected=$3
+	$TMUX respawnw -k -t:0 -- sh -c "
+		exec 2>/dev/null
+		stty raw -echo
+		printf '$_seq'
+		sleep 10
+	" || exit 1
+	sleep 1.5
+	_actual=$($TMUX display -p -t:0 '#{cursor_x}')
+	if [ "$_actual" = "$_expected" ]; then
+		[ -n "$VERBOSE" ] && echo "[PASS] $_label -> cursor_x=$_actual"
+	else
+		echo "[FAIL] $_label: expected cursor_x=$_expected, got '$_actual'"
+		exit_status=1
+	fi
+}
+
+# ------------------------------------------------------------------
+# Test 9: HT (tab) stops at the right margin. Margins 3..6 (0-based right=5).
+# From the left margin the next default tab stop (0-based col 8) is past the
+# right margin, so the tab must clamp the cursor to the right margin (col 5).
+# ------------------------------------------------------------------
+cursor_after "HT clamps to right margin" \
+	'\033[2J\033[H\033[?69h\033[3;6s\033[1;3H\t' \
+	5
+
+# ------------------------------------------------------------------
+# Test 10: CBT (back-tab) does not cross the left margin. Margins 3..8
+# (0-based left=2). From col 8 with no tab stops inside the region, back-tab
+# must clamp the cursor to the left margin (0-based col 2).
+# ------------------------------------------------------------------
+cursor_after "CBT clamps to left margin" \
+	'\033[2J\033[H\033[?69h\033[3;8s\033[1;8H\033[Z' \
+	2
+
+# ------------------------------------------------------------------
+# Test 11: RIS (ESC c) clears the mode. Set ?69, then RIS, then DECRQM -> ;2.
+# ------------------------------------------------------------------
+query_decrpm "$TMP" "?69" '\033[?69h\033c' 9
+check "DECRQM 69 (reset by RIS)" '^[[?69;2$y'
+
+# ------------------------------------------------------------------
+# Test 12: DECALN (ESC # 8) resets margins. Set ?69 and margins, DECALN fills
+# the 80-column screen with E and resets margins to full width; writing 'ZZZ'
+# from home lands at column 1 (not the old left margin), proving the reset.
+# ------------------------------------------------------------------
+DECALN_EXPECTED=ZZZ$(awk 'BEGIN{for(i=0;i<77;i++)printf "E"}')
+capture_row "DECALN resets margins (write from col1)" \
+	'\033[?69h\033[3;8s\033#8\033[HZZZ' \
+	0 "$DECALN_EXPECTED"
+
+# ------------------------------------------------------------------
+# Test 13: resizing the window while margins are active must not leave the
+# right margin pointing past the (smaller) grid. Set margins near the right
+# edge, shrink the width below them, and confirm the server survives and the
+# session still responds (no out-of-bounds crash).
+# ------------------------------------------------------------------
+$TMUX set -g window-size manual
+$TMUX respawnw -k -t:0 -- sh -c "
+	exec 2>/dev/null
+	stty raw -echo
+	printf '\033[?69h\033[60;78s'
+	sleep 10
+" || exit 1
+sleep 1
+$TMUX resizew -x 20 2>/dev/null
+$TMUX resizew -x 80 2>/dev/null
+sleep 0.5
+if $TMUX has-session 2>/dev/null; then
+	[ -n "$VERBOSE" ] && echo "[PASS] resize with margins survives (no OOB)"
+else
+	echo "[FAIL] resize with margins: server died (likely OOB)"
+	exit_status=1
+fi
+
+# ------------------------------------------------------------------
+# Test 14: a wide character shifted against the right margin must not leave a
+# dangling half, and the out-of-margin column must be preserved. Margins 1..6
+# (0-based right=5). Put Y at column 7 (outside), a wide char at columns 5-6
+# (the wide char occupies the right margin edge), then DCH at column 1. The
+# wide char stays whole inside the margins and Y at column 7 is untouched.
+# ------------------------------------------------------------------
+$TMUX respawnw -k -t:0 -- sh -c "
+	exec 2>/dev/null
+	stty raw -echo
+	printf '\033[2J\033[H\033[1;7HY\033[?69h\033[1;6s\033[1;5H\344\275\240\033[1;1H\033[P'
+	sleep 10
+" || exit 1
+sleep 1.5
+widerow=$($TMUX capturep -p -t:0 | sed -n 1p)
+# Expect: three leading spaces, the wide char, a space, then Y at column 7.
+if [ "$widerow" = "   $(printf '\344\275\240') Y" ]; then
+	[ -n "$VERBOSE" ] && echo "[PASS] wide char at right margin -> '$widerow'"
+else
+	echo "[FAIL] wide char at right margin: got '$widerow'"
+	exit_status=1
+fi
+
+# capture_row already keeps the pane alive; reuse it for the DCH wide-char cases.
+
+# ------------------------------------------------------------------
+# Test 15: DCH that splits a wide character at the deletion range end must not
+# destroy the innocent cell before it. Margins 1..10, row "ABCDEfg<W>z", cursor
+# at column 6, DCH 3: the wide char's remnant shifts left but 'E' at column 5
+# must survive. Expect "ABCDE z".
+# ------------------------------------------------------------------
+capture_row "DCH wide-split keeps prior cell" \
+	'\033[2J\033[H\033[?69h\033[1;10s\033[1;1HABCDEfg\344\275\240z\033[1;6H\033[3P' \
+	0 'ABCDE z'
+
+# ------------------------------------------------------------------
+# Test 16: DCH at the left margin that exposes a wide-character orphan must not
+# corrupt the column left of the left margin. Margins 3..10, "AB" at columns
+# 1..2 (outside), "C<W>xyz" from column 3, cursor at the left margin (col 3),
+# DCH 2: 'B' at column 2 (outside the margin) must be preserved. Expect
+# "AB xyz".
+# ------------------------------------------------------------------
+capture_row "DCH at left margin keeps out-of-margin cell" \
+	'\033[2J\033[H\033[?69h\033[3;10s\033[1;1HAB\033[1;3HC\344\275\240xyz\033[1;3H\033[2P' \
+	0 'AB xyz'
+
+# ------------------------------------------------------------------
+# Test 17: DCH deleting a run that both starts on one wide char's padding and
+# ends on another's lead must blank both orphans. Margins 1..20, row "A<W1><W2>xy"
+# (W1 cols 2-3, W2 cols 4-5), cursor on W1's trailing half (col 3), DCH 2 removes
+# W1's padding and W2's lead. Both wide chars are destroyed. Expect "A  xy".
+# ------------------------------------------------------------------
+capture_row "DCH clears both compound wide orphans" \
+	'\033[2J\033[H\033[?69h\033[1;20s\033[1;1HA\344\275\240\345\245\275xy\033[1;3H\033[2P' \
+	0 'A  xy'
+
+# ------------------------------------------------------------------
+# Test 18: DCH spanning the full margin width from the left margin must not
+# clear a wide character left of the left margin. "A<W>xyz" (W at cols 2-3)
+# printed before margins, then margins 3..10, cursor at the left margin (col 3,
+# W's trailing half), DCH 8 (full margin width). W at columns 2-3 is outside the
+# left margin and must be preserved. Expect "A<W>".
+# ------------------------------------------------------------------
+capture_row "DCH full-width from left margin keeps outside wide char" \
+	'\033[2J\033[H\033[1;1HA\344\275\240xyz\033[?69h\033[3;10s\033[1;3H\033[8P' \
+	0 "A$(printf '\344\275\240')"
+
+$TMUX kill-server 2>/dev/null
+
+exit $exit_status
diff --git a/screen-write.c b/screen-write.c
index d92a0b73..70b01160 100644
--- a/screen-write.c
+++ b/screen-write.c
@@ -66,6 +66,27 @@ struct screen_write_cline {
 struct screen_write_citems screen_write_citem_freelist =
     TAILQ_HEAD_INITIALIZER(screen_write_citem_freelist);
 
+/*
+ * Left and right margins. When left-right margin mode (DECLRMM, ?69) is not
+ * enabled these collapse to the full screen width, so the margin-aware paths
+ * behave exactly as before.
+ */
+static u_int
+screen_write_left(struct screen *s)
+{
+	if (s->mode & MODE_LEFT_RIGHT_MARGIN)
+		return (s->rleft);
+	return (0);
+}
+
+static u_int
+screen_write_right(struct screen *s)
+{
+	if (s->mode & MODE_LEFT_RIGHT_MARGIN)
+		return (s->rright);
+	return (screen_size_x(s) - 1);
+}
+
 static struct screen_write_citem *
 screen_write_get_citem(void)
 {
@@ -319,6 +340,8 @@ screen_write_initctx(struct screen_write_ctx *ctx, struct tty_ctx *ttyctx,
 	ttyctx->ocy = s->cy;
 	ttyctx->orlower = s->rlower;
 	ttyctx->orupper = s->rupper;
+	ttyctx->orleft = s->rleft;
+	ttyctx->orright = s->rright;
 
 	if (check_obscured && screen_write_pane_is_obscured(ctx))
 		ttyctx->flags |= TTY_CTX_PANE_OBSCURED;
@@ -546,6 +569,7 @@ screen_write_reset(struct screen_write_ctx *ctx)
 	screen_write_flush(ctx);
 	screen_reset_tabs(s);
 	screen_write_scrollregion(ctx, 0, screen_size_y(s) - 1);
+	screen_write_setmargins(ctx, 0, screen_size_x(s) - 1);
 
 	s->mode = MODE_CURSOR|MODE_WRAP;
 
@@ -1298,13 +1322,21 @@ void
 screen_write_cursorright(struct screen_write_ctx *ctx, u_int nx)
 {
 	struct screen	*s = ctx->s;
-	u_int		 cx = s->cx, cy = s->cy;
+	u_int		 cx = s->cx, cy = s->cy, limit;
 
 	if (nx == 0)
 		nx = 1;
 
-	if (nx > screen_size_x(s) - 1 - cx)
-		nx = screen_size_x(s) - 1 - cx;
+	/*
+	 * Stop at the right margin if the cursor starts at or before it,
+	 * otherwise (already past the margin) at the right edge of the screen.
+	 */
+	limit = screen_write_right(s);
+	if (cx > limit)
+		limit = screen_size_x(s) - 1;
+
+	if (nx > limit - cx)
+		nx = limit - cx;
 	if (nx == 0)
 		return;
 
@@ -1318,13 +1350,21 @@ void
 screen_write_cursorleft(struct screen_write_ctx *ctx, u_int nx)
 {
 	struct screen	*s = ctx->s;
-	u_int		 cx = s->cx, cy = s->cy;
+	u_int		 cx = s->cx, cy = s->cy, limit;
 
 	if (nx == 0)
 		nx = 1;
 
-	if (nx > cx)
-		nx = cx;
+	/*
+	 * Stop at the left margin if the cursor starts at or after it,
+	 * otherwise (already before the margin) at the left edge of the screen.
+	 */
+	limit = screen_write_left(s);
+	if (cx < limit)
+		limit = 0;
+
+	if (nx > cx - limit)
+		nx = cx - limit;
 	if (nx == 0)
 		return;
 
@@ -1347,8 +1387,10 @@ screen_write_backspace(struct screen_write_ctx *ctx)
 		gl = grid_get_line(s->grid, s->grid->hsize + cy - 1);
 		if (gl->flags & GRID_LINE_WRAPPED) {
 			cy--;
-			cx = screen_size_x(s) - 1;
+			cx = screen_write_right(s);
 		}
+	} else if (cx == screen_write_left(s)) {
+		/* Do not move past the left margin. */
 	} else
 		cx--;
 
@@ -1383,10 +1425,23 @@ screen_write_redraw_cells(struct screen_write_ctx *ctx,
 	struct screen		*s = ctx->s;
 	struct grid_cell	 gc, ngc;
 	u_int			 sx = screen_size_x(s), cx, i;
-	int			 xoff = wp->xoff, yoff = wp->yoff;
+	int			 xoff, yoff;
 	struct visible_ranges	*r;
 	struct visible_range	*ri;
 
+	/*
+	 * Without a pane (an overlay such as a popup) there is no window
+	 * geometry to redraw against; the grid is already updated, so request a
+	 * full redraw through the context callback instead.
+	 */
+	if (wp == NULL) {
+		if (ttyctx->redraw_cb != NULL)
+			ttyctx->redraw_cb(ttyctx, yy, 1);
+		return;
+	}
+	xoff = wp->xoff;
+	yoff = wp->yoff;
+
 	r = window_visible_ranges(wp, xoff + px, yoff + yy, nx, NULL);
 	for (i = 0; i < r->used; i++) {
 		ri = &r->ranges[i];
@@ -1477,6 +1532,17 @@ screen_write_redraw_pane(struct screen_write_ctx *ctx, struct tty_ctx *ttyctx)
 	struct screen	*s = ctx->s;
 	u_int		 yy;
 
+	/*
+	 * Without a pane (an overlay such as a popup) request a single full
+	 * redraw through the context callback rather than looping per line.
+	 */
+	if (ctx->wp == NULL) {
+		if (ttyctx->redraw_cb != NULL)
+			ttyctx->redraw_cb(ttyctx, 0,
+			    screen_size_y(s));
+		return;
+	}
+
 	for (yy = 0; yy < screen_size_y(s); yy++)
 		screen_write_redraw_line(ctx, ttyctx, yy);
 }
@@ -1507,6 +1573,9 @@ screen_write_alignmenttest(struct screen_write_ctx *ctx)
 	s->rupper = 0;
 	s->rlower = screen_size_y(s) - 1;
 
+	s->rleft = 0;
+	s->rright = screen_size_x(s) - 1;
+
 	screen_write_collect_clear(ctx, 0, screen_size_y(s) - 1);
 
 	screen_write_initctx(ctx, &ttyctx, 1, 1);
@@ -1594,6 +1663,26 @@ screen_write_insertcharacter(struct screen_write_ctx *ctx, u_int nx, u_int bg)
 	image_redraw_area(ctx, 0, s->cy, screen_size_x(s), 1);
 #endif
 
+	if (s->mode & MODE_LEFT_RIGHT_MARGIN) {
+		u_int	left = screen_write_left(s), right = screen_write_right(s);
+
+		if (s->cx < left || s->cx > right)
+			return;
+		if (nx > right - s->cx + 1)
+			nx = right - s->cx + 1;
+
+		grid_view_insert_cells_right(s->grid, s->cx, s->cy, nx, right, bg);
+
+		screen_write_collect_flush(ctx, 0, __func__);
+		ttyctx.n = nx;
+
+		if (!screen_write_should_draw_line(ctx, s->cy))
+			return;
+
+		screen_write_redraw_line(ctx, &ttyctx, s->cy);
+		return;
+	}
+
 	screen_write_clear_padding(ctx, s->cx);
 	screen_write_clear_padding(ctx, screen_size_x(s) - nx);
 	grid_view_insert_cells(s->grid, s->cx, s->cy, nx, bg);
@@ -1636,6 +1725,27 @@ screen_write_deletecharacter(struct screen_write_ctx *ctx, u_int nx, u_int bg)
 	image_redraw_area(ctx, 0, s->cy, screen_size_x(s), 1);
 #endif
 
+	if (s->mode & MODE_LEFT_RIGHT_MARGIN) {
+		u_int	left = screen_write_left(s), right = screen_write_right(s);
+
+		if (s->cx < left || s->cx > right)
+			return;
+		if (nx > right - s->cx + 1)
+			nx = right - s->cx + 1;
+
+		grid_view_delete_cells_right(s->grid, s->cx, s->cy, nx, left,
+		    right, bg);
+
+		screen_write_collect_flush(ctx, 0, __func__);
+		ttyctx.n = nx;
+
+		if (!screen_write_should_draw_line(ctx, s->cy))
+			return;
+
+		screen_write_redraw_line(ctx, &ttyctx, s->cy);
+		return;
+	}
+
 	screen_write_clear_padding(ctx, s->cx);
 	screen_write_clear_padding(ctx, s->cx + nx);
 	grid_view_delete_cells(s->grid, s->cx, s->cy, nx, bg);
@@ -1722,6 +1832,26 @@ screen_write_insertline(struct screen_write_ctx *ctx, u_int ny, u_int bg)
 	    s->rlower + 1 - s->cy);
 #endif
 
+	if (s->mode & MODE_LEFT_RIGHT_MARGIN) {
+		u_int	left = screen_write_left(s), right = screen_write_right(s);
+
+		if (s->cx < left || s->cx > right)
+			return;
+
+		grid_view_scroll_pad_region(gd, s->cy, s->rlower, left, right, 0,
+		    ny, bg);
+
+		screen_write_collect_flush(ctx, 0, __func__);
+		ttyctx.n = ny;
+
+		if (!screen_write_should_draw_lines(ctx, s->cy,
+		    s->rlower + 1 - s->cy))
+			return;
+
+		screen_write_redraw_pane(ctx, &ttyctx);
+		return;
+	}
+
 	grid_view_insert_lines_region(gd, s->rlower, s->cy, ny, bg);
 
 	if (screen_write_collect_scroll_lines(ctx, SCREEN_SCROLL_IL, ny, bg))
@@ -1767,6 +1897,25 @@ screen_write_deleteline(struct screen_write_ctx *ctx, u_int ny, u_int bg)
 	image_redraw_area(ctx, 0, s->cy, screen_size_x(s), ry);
 #endif
 
+	if (s->mode & MODE_LEFT_RIGHT_MARGIN) {
+		u_int	left = screen_write_left(s), right = screen_write_right(s);
+
+		if (s->cx < left || s->cx > right)
+			return;
+
+		grid_view_scroll_pad_region(gd, s->cy, s->rlower, left, right, 1,
+		    ny, bg);
+
+		screen_write_collect_flush(ctx, 0, __func__);
+		ttyctx.n = ny;
+
+		if (!screen_write_should_draw_lines(ctx, s->cy, ry))
+			return;
+
+		screen_write_redraw_pane(ctx, &ttyctx);
+		return;
+	}
+
 	grid_view_delete_lines_region(gd, s->rlower, s->cy, ny, bg);
 
 	if (screen_write_collect_scroll_lines(ctx, SCREEN_SCROLL_DL, ny, bg))
@@ -1915,6 +2064,19 @@ screen_write_cursormove(struct screen_write_ctx *ctx, int px, int py,
 			py += s->rupper;
 	}
 
+	/*
+	 * Under origin mode with left-right margins, the column is relative to
+	 * the left margin and clamped to the right margin (mirrors the row
+	 * handling above).
+	 */
+	if (origin && px != -1 && (s->mode & MODE_ORIGIN) &&
+	    (s->mode & MODE_LEFT_RIGHT_MARGIN)) {
+		if ((u_int)px > s->rright - s->rleft)
+			px = s->rright;
+		else
+			px += s->rleft;
+	}
+
 	if (px != -1 && (u_int)px > screen_size_x(s) - 1)
 		px = screen_size_x(s) - 1;
 	if (py != -1 && (u_int)py > screen_size_y(s) - 1)
@@ -1942,6 +2104,23 @@ screen_write_reverseindex(struct screen_write_ctx *ctx, u_int bg)
 	image_redraw_scroll(ctx);
 #endif
 
+	if (s->mode & MODE_LEFT_RIGHT_MARGIN) {
+		screen_write_collect_flush(ctx, 0, __func__);
+
+		grid_view_scroll_pad_region(s->grid, s->rupper, s->rlower,
+		    screen_write_left(s), screen_write_right(s), 0, 1, bg);
+
+		screen_write_initctx(ctx, &ttyctx, 1, 1);
+		ttyctx.bg = bg;
+
+		ry = s->rlower + 1 - s->rupper;
+		if (!screen_write_should_draw_lines(ctx, s->rupper, ry))
+			return;
+
+		screen_write_redraw_pane(ctx, &ttyctx);
+		return;
+	}
+
 	grid_view_scroll_region_down(s->grid, s->rupper, s->rlower, bg);
 	screen_write_collect_flush(ctx, 0, __func__);
 
@@ -1982,6 +2161,37 @@ screen_write_scrollregion(struct screen_write_ctx *ctx, u_int rupper,
 	s->rlower = rlower;
 }
 
+/* Set left and right margins (DECSLRM). */
+void
+screen_write_setmargins(struct screen_write_ctx *ctx, u_int rleft, u_int rright)
+{
+	struct screen	*s = ctx->s;
+
+	if (rleft > screen_size_x(s) - 1)
+		rleft = screen_size_x(s) - 1;
+	if (rright > screen_size_x(s) - 1)
+		rright = screen_size_x(s) - 1;
+	if (rleft >= rright)	/* cannot be one column */
+		return;
+
+	screen_write_collect_flush(ctx, 0, __func__);
+
+	s->rleft = rleft;
+	s->rright = rright;
+
+	log_debug("%s: margins now %u-%u", __func__, rleft, rright);
+
+	/*
+	 * The cursor moves to the home position, which is the top-left of the
+	 * scroll region under origin mode and the top-left of the screen
+	 * otherwise (mirrors DECSTBM).
+	 */
+	if (s->mode & MODE_ORIGIN)
+		screen_write_set_cursor(ctx, rleft, s->rupper);
+	else
+		screen_write_set_cursor(ctx, 0, 0);
+}
+
 /* Line feed. */
 void
 screen_write_linefeed(struct screen_write_ctx *ctx, int wrapped, u_int bg)
@@ -1989,6 +2199,7 @@ screen_write_linefeed(struct screen_write_ctx *ctx, int wrapped, u_int bg)
 	struct screen		*s = ctx->s;
 	struct grid		*gd = s->grid;
 	struct grid_line	*gl;
+	struct tty_ctx		 ttyctx;
 	u_int			 rupper = s->rupper, rlower = s->rlower;
 
 	gl = grid_get_line(gd, gd->hsize + s->cy);
@@ -2023,6 +2234,25 @@ screen_write_linefeed(struct screen_write_ctx *ctx, int wrapped, u_int bg)
 	image_redraw_scroll(ctx);
 #endif
 
+	if (s->mode & MODE_LEFT_RIGHT_MARGIN) {
+		u_int	ry;
+
+		screen_write_collect_flush(ctx, 0, __func__);
+
+		grid_view_scroll_pad_region(gd, s->rupper, s->rlower,
+		    screen_write_left(s), screen_write_right(s), 1, 1, bg);
+
+		screen_write_initctx(ctx, &ttyctx, 1, 1);
+		ttyctx.bg = bg;
+
+		ry = s->rlower + 1 - s->rupper;
+		if (!screen_write_should_draw_lines(ctx, s->rupper, ry))
+			return;
+
+		screen_write_redraw_pane(ctx, &ttyctx);
+		return;
+	}
+
 	grid_view_scroll_region_up(gd, s->rupper, s->rlower, bg);
 	screen_write_collect_scroll_up(ctx, bg);
 }
@@ -2033,6 +2263,7 @@ screen_write_scrollup(struct screen_write_ctx *ctx, u_int lines, u_int bg)
 {
 	struct screen	*s = ctx->s;
 	struct grid	*gd = s->grid;
+	struct tty_ctx	 ttyctx;
 	u_int		 i;
 
 	if (lines == 0)
@@ -2047,6 +2278,25 @@ screen_write_scrollup(struct screen_write_ctx *ctx, u_int lines, u_int bg)
 	image_redraw_scroll(ctx);
 #endif
 
+	if (s->mode & MODE_LEFT_RIGHT_MARGIN) {
+		u_int	ry;
+
+		screen_write_collect_flush(ctx, 0, __func__);
+
+		grid_view_scroll_pad_region(gd, s->rupper, s->rlower,
+		    screen_write_left(s), screen_write_right(s), 1, lines, bg);
+
+		screen_write_initctx(ctx, &ttyctx, 1, 1);
+		ttyctx.bg = bg;
+
+		ry = s->rlower + 1 - s->rupper;
+		if (!screen_write_should_draw_lines(ctx, s->rupper, ry))
+			return;
+
+		screen_write_redraw_pane(ctx, &ttyctx);
+		return;
+	}
+
 	for (i = 0; i < lines; i++) {
 		grid_view_scroll_region_up(gd, s->rupper, s->rlower, bg);
 		screen_write_collect_scroll_up(ctx, bg);
@@ -2074,6 +2324,21 @@ screen_write_scrolldown(struct screen_write_ctx *ctx, u_int lines, u_int bg)
 	image_redraw_scroll(ctx);
 #endif
 
+	if (s->mode & MODE_LEFT_RIGHT_MARGIN) {
+		grid_view_scroll_pad_region(gd, s->rupper, s->rlower,
+		    screen_write_left(s), screen_write_right(s), 0, lines, bg);
+
+		screen_write_collect_flush(ctx, 0, __func__);
+		ttyctx.n = lines;
+
+		ry = s->rlower + 1 - s->rupper;
+		if (!screen_write_should_draw_lines(ctx, s->rupper, ry))
+			return;
+
+		screen_write_redraw_pane(ctx, &ttyctx);
+		return;
+	}
+
 	for (i = 0; i < lines; i++)
 		grid_view_scroll_region_down(gd, s->rupper, s->rlower, bg);
 
@@ -2095,7 +2360,17 @@ screen_write_scrolldown(struct screen_write_ctx *ctx, u_int lines, u_int bg)
 void
 screen_write_carriagereturn(struct screen_write_ctx *ctx)
 {
-	screen_write_set_cursor(ctx, 0, -1);
+	struct screen	*s = ctx->s;
+	u_int		 cx = 0;
+
+	/*
+	 * Return to the left margin, unless the cursor is already to the left
+	 * of it, in which case return to the left edge of the screen.
+	 */
+	if (s->cx >= screen_write_left(s))
+		cx = screen_write_left(s);
+
+	screen_write_set_cursor(ctx, cx, -1);
 }
 
 /* Clear to end of screen from cursor. */
@@ -2907,6 +3182,7 @@ screen_write_collect_multiple(struct screen_write_ctx *ctx,
 	if ((gc->flags & GRID_FLAG_TAB) ||
 	    (gc->attr & GRID_ATTR_CHARSET) ||
 	    (s->mode & MODE_INSERT) ||
+	    (s->mode & MODE_LEFT_RIGHT_MARGIN) ||
 	    s->sel != NULL ||
 	    s->cx >= sx ||
 	    ci->used >= sx - s->cx)
@@ -2966,6 +3242,8 @@ screen_write_collect_add(struct screen_write_ctx *ctx,
 		collect = 0;
 	else if (s->mode & MODE_INSERT)
 		collect = 0;
+	else if (s->mode & MODE_LEFT_RIGHT_MARGIN)
+		collect = 0;
 	else if (s->sel != NULL)
 		collect = 0;
 	if (!collect) {
@@ -3071,6 +3349,7 @@ screen_write_cell1(struct screen_write_ctx *ctx, const struct grid_cell *gc,
 	u_int			 sx = screen_size_x(s), sy = screen_size_y(s);
 	u_int			 width = ud->width, cx, xx, not_wrap, i, n, vis;
 	u_int			 ins_width = width;
+	u_int			 mlx, rx;
 	int			 selected, skip = 1, redraw = 0, wrapped = 0;
 	int			 yoff = 0, xoff = 0;
 	struct visible_ranges	*r;
@@ -3080,6 +3359,15 @@ screen_write_cell1(struct screen_write_ctx *ctx, const struct grid_cell *gc,
 	if (width > sx)
 		return;
 
+	/*
+	 * Effective horizontal bounds. Without left-right margin mode these are
+	 * the left edge and the screen width, so the wrap and advance logic is
+	 * unchanged; with margins active rx is one past the right margin and mlx
+	 * is the left margin.
+	 */
+	mlx = screen_write_left(s);
+	rx = screen_write_right(s) + 1;
+
 	/* Flush any existing scrolling. */
 	screen_write_collect_flush(ctx, 1, __func__);
 
@@ -3094,11 +3382,18 @@ screen_write_cell1(struct screen_write_ctx *ctx, const struct grid_cell *gc,
 	if (s->cx <= sx - width)
 		ins_width -= old_width;
 
-	/* Check this will fit on the current line and wrap if not. */
-	if ((s->mode & MODE_WRAP) && s->cx > sx - width) {
+	/*
+	 * Check this will fit on the current line and wrap if not. With
+	 * left-right margins the wrap happens at the right margin and returns
+	 * to the left margin; rx == sx and mlx == 0 without margins so this is
+	 * the original behaviour. Only wrap when the cursor is within the
+	 * margins, matching the region the right margin governs.
+	 */
+	if ((s->mode & MODE_WRAP) && s->cx >= mlx && rx >= width &&
+	    s->cx > rx - width) {
 		log_debug("%s: wrapped at %u,%u", __func__, s->cx, s->cy);
 		screen_write_linefeed(ctx, 1, 8);
-		screen_write_set_cursor(ctx, 0, -1);
+		screen_write_set_cursor(ctx, mlx, -1);
 		screen_write_collect_flush(ctx, 0, __func__);
 		wrapped = 1;
 	}
@@ -3177,10 +3472,13 @@ screen_write_cell1(struct screen_write_ctx *ctx, const struct grid_cell *gc,
 	 * replace it.
 	 */
 	not_wrap = !(s->mode & MODE_WRAP);
-	if (width <= sx - not_wrap && s->cx <= sx - not_wrap - width)
+	if (s->cx >= mlx && width <= rx - not_wrap &&
+	    s->cx <= rx - not_wrap - width)
+		screen_write_set_cursor(ctx, s->cx + width, -1);
+	else if (s->cx < mlx)
 		screen_write_set_cursor(ctx, s->cx + width, -1);
 	else
-		screen_write_set_cursor(ctx, sx - not_wrap, -1);
+		screen_write_set_cursor(ctx, rx - not_wrap, -1);
 
 	/* If not writing, done now. */
 	if (skip)
@@ -3297,7 +3595,8 @@ screen_write_combine(struct screen_write_ctx *ctx, const struct grid_cell *gc)
 		zero_width = 1;
 	else if (utf8_is_vs(ud)) {
 		zero_width = 1;
-		if (options_get_number(oo, "variation-selector-always-wide"))
+		if ((s->mode & MODE_GRAPHEME_CLUSTERS) ||
+		    options_get_number(oo, "variation-selector-always-wide"))
 			force_wide = 1;
 	} else if (ud->width == 0)
 		zero_width = 1;
@@ -3334,15 +3633,20 @@ screen_write_combine(struct screen_write_ctx *ctx, const struct grid_cell *gc)
 		case HANGULJAMO_STATE_NOT_HANGULJAMO:
 			if (utf8_should_combine(ud, &last.data))
 				force_wide = 1;
-			else if (!utf8_has_zwj(&last.data))
+			else if (!utf8_has_zwj(&last.data) &&
+			    ((~s->mode & MODE_GRAPHEME_CLUSTERS) ||
+			    !utf8_grapheme_joins(&last.data, ud)))
 				return (0);
 			break;
 		}
 	}
 
 	/* Check if this combined character would be too long. */
-	if (last.data.size + ud->size > sizeof last.data.data)
+	if (last.data.size + ud->size > sizeof last.data.data) {
+		log_debug("%s: %.*s would be too long, not combining", __func__,
+		    (int)ud->size, ud->data);
 		return (zero_width);
+	}
 
 	/* Combining; flush any pending output. */
 	screen_write_collect_flush(ctx, 0, __func__);
diff --git a/screen.c b/screen.c
index 55fa27e5..bf138de8 100644
--- a/screen.c
+++ b/screen.c
@@ -110,6 +110,9 @@ screen_reinit(struct screen *s)
 	s->rupper = 0;
 	s->rlower = screen_size_y(s) - 1;
 
+	s->rleft = 0;
+	s->rright = screen_size_x(s) - 1;
+
 	s->mode = MODE_CURSOR|MODE_WRAP|(s->mode & MODE_CRLF);
 
 	if (options_get_number(global_options, "extended-keys") == 2)
@@ -378,6 +381,10 @@ screen_resize_cursor(struct screen *s, u_int sx, u_int sy, int reflow,
 	if (sy != screen_size_y(s))
 		screen_resize_y(s, sy, eat_empty, &cy);
 
+	/* Reset the left and right margins (covers a width-only resize). */
+	s->rleft = 0;
+	s->rright = screen_size_x(s) - 1;
+
 	if (reflow)
 		screen_reflow(s, sx, &cx, &cy, cursor);
 
@@ -840,6 +847,12 @@ screen_mode_to_string(int mode)
 		strlcat(tmp, "THEME_UPDATES,", sizeof tmp);
 	if (mode & MODE_SYNC)
 		strlcat(tmp, "SYNC,", sizeof tmp);
+	if (mode & MODE_RESIZE_REPORT)
+		strlcat(tmp, "RESIZE_REPORT,", sizeof tmp);
+	if (mode & MODE_GRAPHEME_CLUSTERS)
+		strlcat(tmp, "GRAPHEME_CLUSTERS,", sizeof tmp);
+	if (mode & MODE_LEFT_RIGHT_MARGIN)
+		strlcat(tmp, "LEFT_RIGHT_MARGIN,", sizeof tmp);
 	if (*tmp != '\0')
 		tmp[strlen(tmp) - 1] = '\0';
 	return (tmp);
diff --git a/server-client.c b/server-client.c
index 1d034ec8..d1840822 100644
--- a/server-client.c
+++ b/server-client.c
@@ -18,7 +18,10 @@
 
 #include <sys/types.h>
 #include <sys/ioctl.h>
+#include <sys/socket.h>
+#include <sys/stat.h>
 #include <sys/uio.h>
+#include <sys/un.h>
 
 #include <errno.h>
 #include <fcntl.h>
@@ -182,6 +185,7 @@ server_client_create(int fd)
 
 	c->fd = -1;
 	c->out_fd = -1;
+	c->oob_fd = -1;
 
 	c->queue = cmdq_new();
 	RB_INIT(&c->files);
@@ -490,6 +494,11 @@ server_client_lost(struct client *c)
 	proc_remove_peer(c->peer);
 	c->peer = NULL;
 
+	if (c->oob_fd != -1) {
+		close(c->oob_fd);
+		c->oob_fd = -1;
+		c->oob_armed = 0;
+	}
 	if (c->out_fd != -1)
 		close(c->out_fd);
 	if (c->fd != -1) {
@@ -2194,10 +2203,7 @@ out:
 	 * accept any more data.
 	 */
 	log_debug("%s: pane %%%u is %s", __func__, wp->id, off ? "off" : "on");
-	if (off)
-		bufferevent_disable(wp->event, EV_READ);
-	else
-		bufferevent_enable(wp->event, EV_READ);
+	window_pane_set_read(wp, !off);
 }
 
 /* Move cursor for pane prompt. */
@@ -2819,6 +2825,7 @@ server_client_dispatch(struct imsg *imsg, void *arg)
 	case MSG_IDENTIFY_LONGFLAGS:
 	case MSG_IDENTIFY_STDIN:
 	case MSG_IDENTIFY_STDOUT:
+	case MSG_IDENTIFY_KITTYOOB:
 	case MSG_IDENTIFY_TERM:
 	case MSG_IDENTIFY_TERMINFO:
 	case MSG_IDENTIFY_TTYNAME:
@@ -3018,6 +3025,127 @@ error:
 }
 
 /* Handle identify message. */
+/*
+ * R3T M1: registry of channels this server has EVER handshaked, keyed by
+ * the socket's identity plus the kitty process that owns the peer end.
+ * A same-window re-attach dups the SAME socketpair (the kitty child's
+ * shell keeps it alive), and kitty's channel accepts only one handshake
+ * -- a second would be parsed as payload -- so a key hit arms without
+ * handshaking. Entries are purged on fail-open (kitty side died).
+ */
+struct kittyoob_reg {
+	dev_t				 dev;
+	ino_t				 ino;
+	pid_t				 pid;
+	TAILQ_ENTRY(kittyoob_reg)	 entry;
+};
+static TAILQ_HEAD(, kittyoob_reg) kittyoob_regs =
+    TAILQ_HEAD_INITIALIZER(kittyoob_regs);
+
+static int
+server_client_kittyoob_key(int fd, struct kittyoob_reg *key)
+{
+	struct stat	 sb;
+	pid_t		 pid = 0;
+	socklen_t	 pidlen = sizeof pid;
+
+	if (fstat(fd, &sb) != 0)
+		return (-1);
+#ifdef LOCAL_PEERPID
+	if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &pidlen) != 0)
+		pid = 0;
+#endif
+	key->dev = sb.st_dev;
+	key->ino = sb.st_ino;
+	key->pid = pid;
+	return (0);
+}
+
+static struct kittyoob_reg *
+server_client_kittyoob_find(const struct kittyoob_reg *key)
+{
+	struct kittyoob_reg	*reg;
+
+	TAILQ_FOREACH(reg, &kittyoob_regs, entry) {
+		if (reg->dev == key->dev && reg->ino == key->ino &&
+		    reg->pid == key->pid)
+			return (reg);
+	}
+	return (NULL);
+}
+
+void
+server_client_kittyoob_purge(int fd)
+{
+	struct kittyoob_reg	 key, *reg;
+
+	if (server_client_kittyoob_key(fd, &key) != 0)
+		return;
+	if ((reg = server_client_kittyoob_find(&key)) != NULL) {
+		TAILQ_REMOVE(&kittyoob_regs, reg, entry);
+		free(reg);
+	}
+}
+
+/*
+ * R3T M0/M1: arm the kitty OOB bulk channel for a terminal client. The
+ * 10-byte KOOB1 handshake must be the first bytes on the socket and must
+ * complete before any tty output exists, so that while armed the ENTIRE
+ * output stream rides the channel (single-stream ordering) and the pty
+ * carries only input/signals/winsize. Called lazily from the first tty
+ * output attempt (tty_out_fd) rather than at identify time so that the
+ * kitty-oob option -- loaded from the configuration file after identify
+ * -- governs even the server-starting client. Failure closes the fd,
+ * which is the sticky never-retry marker.
+ */
+void
+server_client_arm_kittyoob(struct client *c)
+{
+	static const char	 hs[10] = { 'K', 'O', 'O', 'B', '1', '\n',
+				     0, 0, 0, 0 };
+	int			 type;
+	socklen_t		 typelen = sizeof type;
+	struct kittyoob_reg	 key, *reg;
+
+	if (c->oob_fd == -1)
+		return;
+	if (!options_get_number(global_options, "kitty-oob"))
+		goto fail;
+	if (getsockopt(c->oob_fd, SOL_SOCKET, SO_TYPE, &type, &typelen) != 0 ||
+	    type != SOCK_STREAM) {
+		log_debug("client %p KITTYOOB fd %d is not a stream socket",
+		    c, c->oob_fd);
+		goto fail;
+	}
+	if (server_client_kittyoob_key(c->oob_fd, &key) != 0)
+		goto fail;
+	if (server_client_kittyoob_find(&key) != NULL) {
+		setblocking(c->oob_fd, 0);
+		c->oob_armed = 1;
+		log_debug("client %p KITTYOOB re-armed on fd %d (reused "
+		    "channel, no handshake)", c, c->oob_fd);
+		return;
+	}
+	if (write(c->oob_fd, hs, sizeof hs) != sizeof hs) {
+		log_debug("client %p KITTYOOB handshake failed: %s", c,
+		    strerror(errno));
+		goto fail;
+	}
+	reg = xcalloc(1, sizeof *reg);
+	reg->dev = key.dev;
+	reg->ino = key.ino;
+	reg->pid = key.pid;
+	TAILQ_INSERT_TAIL(&kittyoob_regs, reg, entry);
+	setblocking(c->oob_fd, 0);
+	c->oob_armed = 1;
+	log_debug("client %p KITTYOOB armed on fd %d", c, c->oob_fd);
+	return;
+
+fail:
+	close(c->oob_fd);
+	c->oob_fd = -1;
+}
+
 static int
 server_client_dispatch_identify(struct client *c, struct imsg *imsg)
 {
@@ -3100,6 +3228,12 @@ server_client_dispatch_identify(struct client *c, struct imsg *imsg)
 		c->out_fd = imsg_get_fd(imsg);
 		log_debug("client %p IDENTIFY_STDOUT %d", c, c->out_fd);
 		break;
+	case MSG_IDENTIFY_KITTYOOB:
+		if (datalen != 0)
+			return (-1);
+		c->oob_fd = imsg_get_fd(imsg);
+		log_debug("client %p IDENTIFY_KITTYOOB %d", c, c->oob_fd);
+		break;
 	case MSG_IDENTIFY_ENVIRON:
 		if (datalen == 0 || data[datalen - 1] != '\0')
 			return (-1);
@@ -3152,6 +3286,14 @@ server_client_dispatch_identify(struct client *c, struct imsg *imsg)
 			close(c->out_fd);
 		c->out_fd = -1;
 	}
+	/*
+	 * R3T M0/M1: control clients and failed tty inits never arm.
+	 * Terminal clients keep the fd for the lazy arm at first output.
+	 */
+	if (c->oob_fd != -1 && !(c->flags & CLIENT_TERMINAL)) {
+		close(c->oob_fd);
+		c->oob_fd = -1;
+	}
 	if (c->flags & (CLIENT_CONTROL|CLIENT_TERMINAL))
 		events_fire_client("client-created", c);
 
diff --git a/server.c b/server.c
index 4da3e17f..3d941813 100644
--- a/server.c
+++ b/server.c
@@ -177,10 +177,11 @@ int
 server_start(struct tmuxproc *client, uint64_t flags, struct event_base *base,
     int lockfd, char *lockfile)
 {
-	int		 fd;
+	int		 fd, oobfd;
 	sigset_t	 set, oldset;
 	struct client	*c = NULL;
 	char		*cause = NULL;
+	const char	*oobenv, *errstr;
 	struct timeval	 tv = { .tv_sec = 3600 };
 
 	sigfillset(&set);
@@ -195,6 +196,29 @@ server_start(struct tmuxproc *client, uint64_t flags, struct event_base *base,
 	proc_clear_signals(client, 0);
 	server_client_flags = flags;
 
+	/*
+	 * R3T M0: the daemon inherited the first client's environment and
+	 * descriptors. Drop any kitty OOB channel copy so the server never
+	 * holds an orphaned channel (it pins kitty's reader thread) and no
+	 * pane inherits the gate variables. The usable channel fd arrives
+	 * per-client via MSG_IDENTIFY_KITTYOOB instead.
+	 */
+	if ((oobenv = getenv("KITTY_TUI_OOB_FD")) != NULL) {
+		oobfd = strtonum(oobenv, 0, 0x7fffffff, &errstr);
+		if (errstr == NULL)
+			close(oobfd);
+		unsetenv("KITTY_TUI_OOB_FD");
+	}
+	unsetenv("KITTY_ENABLE_TUI_OOB");
+	/* global_environ was captured in main() before the fork; scrub the
+	 * struct too or every pane inherits the booby-trap variables. An
+	 * inherited TMUX_TUI_OOB_FD (this server running inside another
+	 * tmux's pane) is equally stale here: panes get FRESH offers. */
+	environ_unset(global_environ, "KITTY_TUI_OOB_FD");
+	environ_unset(global_environ, "KITTY_ENABLE_TUI_OOB");
+	unsetenv("TMUX_TUI_OOB_FD");
+	environ_unset(global_environ, "TMUX_TUI_OOB_FD");
+
 	if (event_reinit(base) != 0)
 		fatalx("event_reinit failed");
 	server_proc = proc_start("server");
diff --git a/session.c b/session.c
index 8a2af80f..e6216eef 100644
--- a/session.c
+++ b/session.c
@@ -249,6 +249,7 @@ void
 session_update_activity(struct session *s, struct timeval *from)
 {
 	struct timeval	 tv;
+	long long	 lock;
 
 	if (from == NULL)
 		gettimeofday(&s->activity_time, NULL);
@@ -265,9 +266,11 @@ session_update_activity(struct session *s, struct timeval *from)
 		evtimer_set(&s->lock_timer, session_lock_timer, s);
 
 	if (s->attached != 0) {
+		lock = options_get_number(s->options, "lock-after-time");
 		timerclear(&tv);
-		tv.tv_sec = options_get_number(s->options, "lock-after-time");
-		if (tv.tv_sec != 0)
+		tv.tv_sec = lock / 1000;
+		tv.tv_usec = (lock % 1000) * 1000;
+		if (lock != 0)
 			evtimer_add(&s->lock_timer, &tv);
 	}
 }
diff --git a/spawn.c b/spawn.c
index e4b71c5c..d4d86153 100644
--- a/spawn.c
+++ b/spawn.c
@@ -17,9 +17,11 @@
  */
 
 #include <sys/types.h>
+#include <sys/socket.h>
 #include <sys/wait.h>
 
 #include <errno.h>
+#include <fcntl.h>
 #include <signal.h>
 #include <stdio.h>
 #include <stdlib.h>
@@ -254,8 +256,9 @@ spawn_pane(struct spawn_context *sc, char **cause)
 	char			**argv, *cp, **argvp, *argv0, *cwd, *new_cwd;
 	char			  path[PATH_MAX];
 	const char		 *cmd, *tmp, *home = find_home();
+	int			  oob_pair[2] = { -1, -1 };
 	const char		 *actual_cwd = NULL;
-	int			  argc;
+	int			  argc, retries;
 	u_int			  idx;
 	struct termios		  now;
 	u_int			  hlimit;
@@ -481,8 +484,32 @@ spawn_pane(struct spawn_context *sc, char **cause)
 	else if (chdir("/") == 0)
 		actual_cwd = "/";
 
+	/*
+	 * R3T M2: offer the pane a kitty OOB bulk channel. The child end is
+	 * dup2'd to fd 3 between fork and closefrom, so TMUX_TUI_OOB_FD can
+	 * be a static "3". A pane that never uses the channel costs one idle
+	 * socketpair; a respawn drops any previous channel first.
+	 */
+	if (new_wp->oob_fd != -1) {
+		close(new_wp->oob_fd);
+		new_wp->oob_fd = -1;
+	}
+	if (options_get_number(global_options, "kitty-oob-pane")) {
+		if (socketpair(AF_UNIX, SOCK_STREAM, 0, oob_pair) != 0)
+			oob_pair[0] = oob_pair[1] = -1;
+		else
+			environ_set(child, "TMUX_TUI_OOB_FD", 0, "3");
+	}
+
 	/* Fork the new process. */
-	new_wp->pid = fdforkpty(ptm_fd, &new_wp->fd, new_wp->tty, NULL, &ws);
+	for (retries = 0; ; retries++) {
+		new_wp->pid = fdforkpty(ptm_fd, &new_wp->fd, new_wp->tty, NULL,
+		    &ws);
+		if (new_wp->pid != -1 || errno != ENXIO || retries == 10)
+			break;
+		/* macOS may race the ptmx slot table after closing the master. */
+		usleep(20000);
+	}
 	if (new_wp->pid == -1) {
 		xasprintf(cause, "fork failed: %s", strerror(errno));
 		if (actual_cwd != NULL &&
@@ -490,6 +517,10 @@ spawn_pane(struct spawn_context *sc, char **cause)
 		    (home == NULL || chdir(home) != 0))
 			chdir("/");
 		new_wp->fd = -1;
+		if (oob_pair[0] != -1) {
+			close(oob_pair[0]);
+			close(oob_pair[1]);
+		}
 		if (~sc->flags & SPAWN_RESPAWN) {
 			server_client_remove_pane(new_wp);
 			layout_close_pane(new_wp);
@@ -505,6 +536,12 @@ spawn_pane(struct spawn_context *sc, char **cause)
 	 * directory back.
 	 */
 	if (new_wp->pid != 0) {
+		if (oob_pair[1] != -1)
+			close(oob_pair[1]);
+		if (oob_pair[0] != -1) {
+			fcntl(oob_pair[0], F_SETFD, FD_CLOEXEC);
+			new_wp->oob_fd = oob_pair[0];
+		}
 		if (actual_cwd != NULL &&
 		    chdir(path) != 0 &&
 		    (home == NULL || chdir(home) != 0))
@@ -548,8 +585,10 @@ spawn_pane(struct spawn_context *sc, char **cause)
 		_exit(1);
 
 	/* Clean up file descriptors and signals and update the environment. */
+	if (oob_pair[1] != -1 && dup2(oob_pair[1], 3) == -1)
+		_exit(1);
 	proc_clear_signals(server_proc, 1);
-	closefrom(STDERR_FILENO + 1);
+	closefrom(oob_pair[1] != -1 ? 4 : STDERR_FILENO + 1);
 	sigprocmask(SIG_SETMASK, &oldset, NULL);
 	log_close();
 	environ_push(child);
diff --git a/status.c b/status.c
index ca042501..17f65511 100644
--- a/status.c
+++ b/status.c
@@ -40,6 +40,7 @@ status_timer_callback(__unused int fd, __unused short events, void *arg)
 	struct client	*c = arg;
 	struct session	*s = c->session;
 	struct timeval	 tv;
+	long long	 interval;
 
 	evtimer_del(&c->status.timer);
 
@@ -49,12 +50,14 @@ status_timer_callback(__unused int fd, __unused short events, void *arg)
 	if (c->message_string == NULL && c->prompt == NULL)
 		c->flags |= CLIENT_REDRAWSTATUS;
 
+	interval = options_get_number(s->options, "status-interval");
 	timerclear(&tv);
-	tv.tv_sec = options_get_number(s->options, "status-interval");
+	tv.tv_sec = interval / 1000;
+	tv.tv_usec = (interval % 1000) * 1000;
 
-	if (tv.tv_sec != 0)
+	if (interval != 0)
 		evtimer_add(&c->status.timer, &tv);
-	log_debug("client %p, status interval %d", c, (int)tv.tv_sec);
+	log_debug("client %p, status interval %lldms", c, interval);
 }
 
 /* Start status timer for client. */
diff --git a/tmux-protocol.h b/tmux-protocol.h
index 396f10bc..a54f7d3a 100644
--- a/tmux-protocol.h
+++ b/tmux-protocol.h
@@ -40,6 +40,13 @@ enum msgtype {
 	MSG_IDENTIFY_LONGFLAGS,
 	MSG_IDENTIFY_TERMINFO,
 
+	/*
+	 * Local extension, sent without a protocol version bump: a server that
+	 * does not know it ignores the message and closes the passed fd. The
+	 * explicit value keeps it clear of identify messages added upstream.
+	 */
+	MSG_IDENTIFY_KITTYOOB = 190,
+
 	MSG_COMMAND = 200,
 	MSG_DETACH,
 	MSG_DETACHKILL,
diff --git a/tmux.1 b/tmux.1
index 1d4755d9..ef0399a2 100644
--- a/tmux.1
+++ b/tmux.1
@@ -4736,6 +4736,31 @@ options, the
 .Sx STYLES
 section.
 .Pp
+.Em Number Ns -type
+options which hold a length of time accept an optional unit after the value:
+.Ic ms
+(milliseconds),
+.Ic s
+(seconds),
+.Ic m
+(minutes) or
+.Ic h
+(hours).
+Without a unit the value is in the unit shown for the option by
+.Ic customize\-mode ,
+which is milliseconds for most options but seconds for
+.Ic lock\-after\-time
+and
+.Ic status\-interval ;
+so, for example,
+.Ql set \-g status\-interval 500ms
+updates the status line twice a second while
+.Ql set \-g status\-interval 5
+updates it every five seconds.
+.Ic show\-options
+prints such a value in the option's own unit if it can be given exactly in it
+and in milliseconds otherwise.
+.Pp
 The
 .Nm
 server has a set of global server options which do not apply to any particular
diff --git a/tmux.h b/tmux.h
index 3a7cf686..b9f967e1 100644
--- a/tmux.h
+++ b/tmux.h
@@ -761,6 +761,9 @@ enum tty_code_code {
 #define MODE_KEYS_EXTENDED_2 0x40000
 #define MODE_THEME_UPDATES 0x80000
 #define MODE_SYNC 0x100000
+#define MODE_RESIZE_REPORT 0x200000
+#define MODE_GRAPHEME_CLUSTERS 0x400000
+#define MODE_LEFT_RIGHT_MARGIN 0x800000
 
 #define ALL_MODES 0xffffff
 #define ALL_MOUSE_MODES (MODE_MOUSE_STANDARD|MODE_MOUSE_BUTTON|MODE_MOUSE_ALL)
@@ -1161,6 +1164,9 @@ struct screen {
 	u_int				 rupper;  /* scroll region top */
 	u_int				 rlower;  /* scroll region bottom */
 
+	u_int				 rleft;   /* left margin (DECSLRM) */
+	u_int				 rright;  /* right margin (DECSLRM) */
+
 	int				 mode;
 	int				 default_mode;
 
@@ -1480,6 +1486,13 @@ struct window_pane {
 	struct style_line_entry border_status_line;
 
 	int		 pipe_fd;
+	/* R3T M2: kitty OOB bulk channel offered to the pane child. */
+	int		 oob_fd;
+	struct bufferevent *oob_event;
+	int		 oob_broken;
+	u_int		 oob_reads;
+	uint64_t	 oob_bytes;
+	u_int		 pty_reads;
 	pid_t		 pipe_pid;
 	struct bufferevent *pipe_event;
 	struct window_pane_offset pipe_offset;
@@ -1924,6 +1937,8 @@ struct tty {
 	struct event	 event_in;
 	struct evbuffer	*in;
 	struct event	 event_out;
+	/* R3T M1: writability event for the kitty OOB channel fd. */
+	struct event	 event_oob;
 	struct evbuffer	*out;
 	struct event	 timer;
 	size_t		 discarded;
@@ -2043,6 +2058,8 @@ struct tty_ctx {
 
 	u_int			 orupper;
 	u_int			 orlower;
+	u_int			 orleft;
+	u_int			 orright;
 
 	/* Target region (usually pane) offset and size. */
 	int			 xoff;
@@ -2376,6 +2393,10 @@ struct client {
 	pid_t			 pid;
 	int			 fd;
 	int			 out_fd;
+	/* R3T M0: kitty OOB bulk channel (opt-in, terminal clients only). */
+	int			 oob_fd;
+	int			 oob_armed;
+	int			 oob_failopens;
 	struct event		 event;
 	int			 retval;
 
@@ -2623,6 +2644,7 @@ enum options_table_type {
 #define OPTIONS_TABLE_IS_HOOK 0x2
 #define OPTIONS_TABLE_IS_STYLE 0x4
 #define OPTIONS_TABLE_IS_COLOUR 0x8
+#define OPTIONS_TABLE_IS_TIME 0x10
 
 struct options_table_entry {
 	const char		 *name;
@@ -2975,6 +2997,8 @@ struct options_entry *options_empty(struct options *,
 struct options_entry *options_default(struct options *,
 		     const struct options_table_entry *);
 char		*options_default_to_string(const struct options_table_entry *);
+const char	*options_value_unit(const struct options_table_entry *,
+		     const char *);
 const char	*options_name(struct options_entry *);
 struct options	*options_owner(struct options_entry *);
 void		*options_get_monitor_data(struct options_entry *);
@@ -3494,6 +3518,8 @@ void	 server_client_set_session(struct client *, struct session *);
 void	 server_client_set_program_status(struct client *);
 void	 server_client_program_status_changed(struct window_pane *);
 void	 server_client_lost(struct client *);
+void	 server_client_arm_kittyoob(struct client *);
+void	 server_client_kittyoob_purge(int);
 void	 server_client_suspend(struct client *);
 void	 server_client_detach(struct client *, enum msgtype);
 void	 server_client_exec(struct client *, const char *);
@@ -3731,6 +3757,8 @@ void	 grid_view_clear_history(struct grid *, u_int);
 void	 grid_view_clear(struct grid *, u_int, u_int, u_int, u_int, u_int);
 void	 grid_view_scroll_region_up(struct grid *, u_int, u_int, u_int);
 void	 grid_view_scroll_region_down(struct grid *, u_int, u_int, u_int);
+void	 grid_view_scroll_pad_region(struct grid *, u_int, u_int, u_int, u_int,
+	     int, u_int, u_int);
 void	 grid_view_insert_lines(struct grid *, u_int, u_int, u_int);
 void	 grid_view_insert_lines_region(struct grid *, u_int, u_int, u_int,
 	     u_int);
@@ -3738,7 +3766,11 @@ void	 grid_view_delete_lines(struct grid *, u_int, u_int, u_int);
 void	 grid_view_delete_lines_region(struct grid *, u_int, u_int, u_int,
 	     u_int);
 void	 grid_view_insert_cells(struct grid *, u_int, u_int, u_int, u_int);
+void	 grid_view_insert_cells_right(struct grid *, u_int, u_int, u_int, u_int,
+	     u_int);
 void	 grid_view_delete_cells(struct grid *, u_int, u_int, u_int, u_int);
+void	 grid_view_delete_cells_right(struct grid *, u_int, u_int, u_int, u_int,
+	     u_int, u_int);
 char	*grid_view_string_cells(struct grid *, u_int, u_int, u_int);
 
 /* screen-write.c */
@@ -3800,6 +3832,7 @@ void	 screen_write_clearstartofline(struct screen_write_ctx *, u_int);
 void	 screen_write_cursormove(struct screen_write_ctx *, int, int, int);
 void	 screen_write_reverseindex(struct screen_write_ctx *, u_int);
 void	 screen_write_scrollregion(struct screen_write_ctx *, u_int, u_int);
+void	 screen_write_setmargins(struct screen_write_ctx *, u_int, u_int);
 void	 screen_write_linefeed(struct screen_write_ctx *, int, u_int);
 void	 screen_write_scrollup(struct screen_write_ctx *, u_int, u_int);
 void	 screen_write_scrolldown(struct screen_write_ctx *, u_int, u_int);
@@ -3897,6 +3930,7 @@ struct window	*window_find_by_id(u_int);
 void		 window_update_activity(struct window *);
 struct window	*window_create(u_int, u_int, u_int, u_int);
 void		 window_pane_set_event(struct window_pane *);
+void		 window_pane_set_read(struct window_pane *, int);
 void		 window_pane_utmp_add(struct window_pane *);
 void		 window_pane_utmp_remove(struct window_pane *);
 void		 window_pane_wait_finish(struct window_pane *);
@@ -4011,6 +4045,8 @@ int		 window_pane_get_bg_control_client(struct window_pane *);
 int		 window_get_bg_client(struct window_pane *);
 enum client_theme window_pane_get_theme(struct window_pane *);
 void		 window_pane_send_theme_update(struct window_pane *);
+void		 window_pane_send_resize_report(struct window_pane *, u_int,
+		     u_int);
 enum pane_lines	 window_pane_get_pane_lines(struct window_pane *);
 enum pane_lines	 window_get_pane_lines(struct window *);
 int		 window_get_pane_status(struct window *);
@@ -4342,6 +4378,8 @@ int		 utf8_is_vs(const struct utf8_data *);
 int		 utf8_is_hangul_filler(const struct utf8_data *);
 int		 utf8_should_combine(const struct utf8_data *,
 		    const struct utf8_data *);
+int		 utf8_grapheme_joins(const struct utf8_data *,
+		    const struct utf8_data *);
 enum hanguljamo_state hanguljamo_check_state(const struct utf8_data *,
 		    const struct utf8_data *);
 
diff --git a/tty.c b/tty.c
index ab4cf08d..8054f29d 100644
--- a/tty.c
+++ b/tty.c
@@ -281,6 +281,53 @@ tty_block_maybe(struct tty *tty, int expired)
 	return (1);
 }
 
+/*
+ * R3T M0: while the kitty OOB channel is armed, every output byte goes
+ * through it and the pty carries no output at all (single-stream ordering;
+ * kitty drains the channel into the same parse arena as the pty).
+ */
+static int
+tty_out_fd(struct tty *tty)
+{
+	struct client	*c = tty->client;
+
+	if (c->oob_fd != -1 && !c->oob_armed)
+		server_client_arm_kittyoob(c);
+	if (c->oob_armed && c->oob_fd != -1)
+		return (c->oob_fd);
+	return (c->fd);
+}
+
+/* R3T M1: writability waits must watch whichever fd output rides on. */
+static struct event *
+tty_out_event(struct tty *tty)
+{
+	struct client	*c = tty->client;
+
+	if (c->oob_armed && c->oob_fd != -1)
+		return (&tty->event_oob);
+	return (&tty->event_out);
+}
+
+/* R3T M0 sticky fail-open: the channel died; fall back to the tty for
+ * good. Unwritten bytes stay buffered, so output resumes on c->fd at the
+ * exact unwritten offset. Never re-arms. */
+static void
+tty_oob_failopen(struct tty *tty)
+{
+	struct client	*c = tty->client;
+
+	log_debug("%s: kitty OOB channel failed (%s), falling back to tty",
+	    c->name, strerror(errno));
+	if (event_initialized(&tty->event_oob))
+		event_del(&tty->event_oob);
+	server_client_kittyoob_purge(c->oob_fd);
+	close(c->oob_fd);
+	c->oob_fd = -1;
+	c->oob_armed = 0;
+	c->oob_failopens++;
+}
+
 static void
 tty_write_callback(__unused int fd, __unused short events, void *data)
 {
@@ -289,9 +336,19 @@ tty_write_callback(__unused int fd, __unused short events, void *data)
 	size_t		 size = EVBUFFER_LENGTH(tty->out);
 	int		 nwrite;
 
-	nwrite = evbuffer_write(tty->out, c->fd);
-	if (nwrite == -1)
+	nwrite = evbuffer_write(tty->out, tty_out_fd(tty));
+	if (nwrite == -1) {
+		if (c->oob_armed) {
+			if (errno == EAGAIN || errno == EINTR) {
+				event_add(tty_out_event(tty), NULL);
+				return;
+			}
+			tty_oob_failopen(tty);
+		}
+		if (EVBUFFER_LENGTH(tty->out) != 0)
+			event_add(tty_out_event(tty), NULL);
 		return;
+	}
 	log_debug("%s: wrote %d bytes (of %zu)", c->name, nwrite, size);
 
 	if (c->redraw > 0) {
@@ -305,7 +362,7 @@ tty_write_callback(__unused int fd, __unused short events, void *data)
 		return;
 
 	if (EVBUFFER_LENGTH(tty->out) != 0)
-		event_add(&tty->event_out, NULL);
+		event_add(tty_out_event(tty), NULL);
 }
 
 int
@@ -338,6 +395,9 @@ tty_open(struct tty *tty, char **cause)
 		fatal("out of memory");
 
 	event_set(&tty->event_out, c->fd, EV_WRITE, tty_write_callback, tty);
+	if (c->oob_fd != -1)
+		event_set(&tty->event_oob, c->oob_fd, EV_WRITE,
+		    tty_write_callback, tty);
 	tty->out = evbuffer_new();
 	if (tty->out == NULL)
 		fatal("out of memory");
@@ -537,6 +597,8 @@ tty_stop_tty(struct tty *tty)
 
 	event_del(&tty->event_in);
 	event_del(&tty->event_out);
+	if (event_initialized(&tty->event_oob))
+		event_del(&tty->event_oob);
 
 	/*
 	 * Be flexible about error handling and try not kill the server just
@@ -611,6 +673,8 @@ tty_close(struct tty *tty)
 		event_del(&tty->event_in);
 		evbuffer_free(tty->out);
 		event_del(&tty->event_out);
+		if (event_initialized(&tty->event_oob))
+			event_del(&tty->event_oob);
 
 		tty_term_free(tty->term);
 		tty_keys_free(tty);
@@ -666,14 +730,20 @@ tty_raw(struct tty *tty, const char *s)
 
 	slen = strlen(s);
 	for (i = 0; i < 5; i++) {
-		n = write(c->fd, s, slen);
+		n = write(tty_out_fd(tty), s, slen);
 		if (n >= 0) {
 			s += n;
 			slen -= n;
 			if (slen == 0)
 				break;
-		} else if (n == -1 && errno != EAGAIN)
+		} else if (n == -1 && errno != EAGAIN) {
+			if (c->oob_armed) {
+				/* R3T M0: fail open and retry on the tty. */
+				tty_oob_failopen(tty);
+				continue;
+			}
 			break;
+		}
 		usleep(100);
 	}
 }
@@ -740,8 +810,8 @@ tty_add(struct tty *tty, const char *buf, size_t len)
 	if (tty_log_fd != -1)
 		write(tty_log_fd, buf, len);
 	if ((tty->flags & TTY_STARTED) &&
-	    !event_pending(&tty->event_out, EV_WRITE, NULL))
-		event_add(&tty->event_out, NULL);
+	    !event_pending(tty_out_event(tty), EV_WRITE, NULL))
+		event_add(tty_out_event(tty), NULL);
 }
 
 void
@@ -1703,6 +1773,7 @@ void
 tty_cmd_insertline(struct tty *tty, const struct tty_ctx *ctx)
 {
 	if ((ctx->flags & TTY_CTX_WINDOW_BIGGER) ||
+	    ctx->orleft != 0 || ctx->orright != ctx->sx - 1 ||
 	    !tty_full_width(tty, ctx) ||
 	    tty_fake_bce(tty, &ctx->defaults, ctx->bg) ||
 	    !tty_term_has(tty->term, TTYC_CSR) ||
@@ -1727,6 +1798,7 @@ void
 tty_cmd_deleteline(struct tty *tty, const struct tty_ctx *ctx)
 {
 	if ((ctx->flags & TTY_CTX_WINDOW_BIGGER) ||
+	    ctx->orleft != 0 || ctx->orright != ctx->sx - 1 ||
 	    !tty_full_width(tty, ctx) ||
 	    tty_fake_bce(tty, &ctx->defaults, ctx->bg) ||
 	    !tty_term_has(tty->term, TTYC_CSR) ||
@@ -1816,6 +1888,7 @@ tty_cmd_linefeed(struct tty *tty, const struct tty_ctx *ctx)
 		return;
 
 	if ((ctx->flags & TTY_CTX_WINDOW_BIGGER) ||
+	    ctx->orleft != 0 || ctx->orright != ctx->sx - 1 ||
 	    (!tty_full_width(tty, ctx) && !tty_use_margin(tty)) ||
 	    tty_fake_bce(tty, &ctx->defaults, 8) ||
 	    !tty_term_has(tty->term, TTYC_CSR) ||
@@ -1860,6 +1933,7 @@ tty_cmd_scrollup(struct tty *tty, const struct tty_ctx *ctx)
 	u_int			 i;
 
 	if ((ctx->flags & TTY_CTX_WINDOW_BIGGER) ||
+	    ctx->orleft != 0 || ctx->orright != ctx->sx - 1 ||
 	    (!tty_full_width(tty, ctx) && !tty_use_margin(tty)) ||
 	    tty_fake_bce(tty, &ctx->defaults, 8) ||
 	    !tty_term_has(tty->term, TTYC_CSR) ||
diff --git a/utf8-combined.c b/utf8-combined.c
index d358ac45..0940a0db 100644
--- a/utf8-combined.c
+++ b/utf8-combined.c
@@ -383,3 +383,32 @@ hanguljamo_check_state(const struct utf8_data *p_ud, const struct utf8_data *ud)
 	}
 	return (HANGULJAMO_STATE_NOT_HANGULJAMO);
 }
+
+#ifdef HAVE_UTF8PROC
+/*
+ * Would UAX #29 keep the new character in the same extended grapheme cluster
+ * as the existing combined character (DECSET 2027)? Regional indicators are
+ * excluded: pair state lives in utf8_should_combine.
+ */
+int
+utf8_grapheme_joins(const struct utf8_data *prev, const struct utf8_data *add)
+{
+	wchar_t	a;
+
+	if (prev->size == 0)
+		return (0);
+	if (utf8_towc(add, &a) != UTF8_DONE)
+		return (0);
+	if (a >= 0x1F1E6 && a <= 0x1F1FF)
+		return (0);
+	return (!utf8proc_grapheme_breakable((const char *)prev->data,
+	    prev->size, a));
+}
+#else
+int
+utf8_grapheme_joins(__unused const struct utf8_data *prev,
+    __unused const struct utf8_data *add)
+{
+	return (0);
+}
+#endif
diff --git a/window-customize.c b/window-customize.c
index f482031b..af8d85a9 100644
--- a/window-customize.c
+++ b/window-customize.c
@@ -670,6 +670,26 @@ window_customize_build_array(struct window_customize_modedata *data,
 	return (count);
 }
 
+/*
+ * Get the unit to show after an option value. Time options write their own
+ * unit when the value cannot be given in the default one, so there is nothing
+ * to add in that case.
+ */
+static const char *
+window_customize_unit(const struct options_table_entry *oe, const char *value,
+    const char **space)
+{
+	const char	*unit;
+
+	unit = options_value_unit(oe, value);
+	if (unit == NULL) {
+		*space = "";
+		return ("");
+	}
+	*space = " ";
+	return (unit);
+}
+
 static u_int
 window_customize_build_option(struct window_customize_modedata *data,
     struct mode_tree_item *top, enum window_customize_scope scope,
@@ -680,6 +700,7 @@ window_customize_build_option(struct window_customize_modedata *data,
 	const struct options_table_entry	*oe = options_table_entry(o);
 	struct options				*oo = options_owner(o);
 	const char				*name = options_name(o);
+	const char				*unit;
 	struct window_customize_itemdata	*item;
 	char					*text, *expanded, *value;
 	int					 global = 0, array = 0;
@@ -726,11 +747,6 @@ window_customize_build_option(struct window_customize_modedata *data,
 	format_add(ft, "option_scope", "%s", text);
 	free(text);
 
-	if (oe != NULL && oe->unit != NULL)
-		format_add(ft, "option_unit", "%s", oe->unit);
-	else
-		format_add(ft, "option_unit", "%s", "");
-
 	if (is_monitor) {
 		value = hooks_monitor_to_string(o);
 		if (value != NULL) {
@@ -744,8 +760,11 @@ window_customize_build_option(struct window_customize_modedata *data,
 	if (!array) {
 		value = options_to_string(o, NULL, 0);
 		format_add(ft, "option_value", "%s", value);
+		unit = options_value_unit(oe, value);
 		free(value);
-	}
+	} else
+		unit = options_value_unit(oe, NULL);
+	format_add(ft, "option_unit", "%s", unit == NULL ? "" : unit);
 
 	if (filter != NULL) {
 		expanded = format_expand(ft, filter);
@@ -1235,10 +1254,6 @@ window_customize_draw_option(struct window_customize_modedata *data,
 	is_user_hook = (*name == '@' && hooks_is_event(name));
 	is_any_hook = (is_hook || is_monitor || is_user_hook);
 
-	if (oe != NULL && oe->unit != NULL) {
-		space = " ";
-		unit = oe->unit;
-	}
 	ft = format_create_from_state(NULL, NULL, &fs);
 
 	if (oe == NULL || oe->text == NULL) {
@@ -1328,6 +1343,7 @@ monitor:
 		goto out;
 
 	value = options_to_string(o, array_key, 0);
+	unit = window_customize_unit(oe, value, &space);
 	if (oe != NULL && array_key == NULL) {
 		default_value = options_default_to_string(oe);
 		if (strcmp(default_value, value) == 0) {
@@ -1399,6 +1415,7 @@ monitor:
 			goto out;
 	}
 	if (default_value != NULL) {
+		unit = window_customize_unit(oe, default_value, &space);
 		if (!window_customize_write_value(ctx, cx, sx, sy - (s->cy - cy),
 		    0, "The default is: ", "%s%s%s", default_value, space, unit))
 			goto out;
@@ -1432,6 +1449,7 @@ monitor:
 		if (parent != NULL) {
 			free(value);
 			value = options_to_string(parent, NULL, 0);
+			unit = window_customize_unit(oe, value, &space);
 			xsnprintf(label, sizeof label,
 			    "Window value (from window %u): ", fs.wl->idx);
 			if (!window_customize_write_value(ctx, s->cx, sx,
@@ -1445,6 +1463,7 @@ monitor:
 		if (parent != NULL) {
 			free(value);
 			value = options_to_string(parent, NULL, 0);
+			unit = window_customize_unit(oe, value, &space);
 			if (!window_customize_write_value(ctx, s->cx, sx,
 			    sy - (s->cy - cy), 0, "Global value: ", "%s%s%s",
 			    value, space, unit))
diff --git a/window.c b/window.c
index e32aaa2b..6faef986 100644
--- a/window.c
+++ b/window.c
@@ -623,6 +623,32 @@ window_pane_send_resize(struct window_pane *wp, u_int sx, u_int sy)
 		if (errno != EINVAL && errno != ENXIO)
 #endif
 		fatal("ioctl failed");
+	window_pane_send_resize_report(wp, sx, sy);
+}
+
+/*
+ * Send an in-band resize report (DECSET 2048) to the pane. The report pairs
+ * with the TIOCSWINSZ ioctl so applications that enable the mode see resizes
+ * as ordered escape sequences on their input instead of only SIGWINCH.
+ */
+void
+window_pane_send_resize_report(struct window_pane *wp, u_int sx, u_int sy)
+{
+	struct window	*w;
+	char		 buf[64];
+	int		 len;
+
+	if (wp == NULL || window_pane_exited(wp))
+		return;
+	if (~wp->screen->mode & MODE_RESIZE_REPORT)
+		return;
+	w = wp->window;
+
+	len = xsnprintf(buf, sizeof buf, "\033[48;%u;%u;%u;%ut", sy, sx,
+	    sy * w->ypixel, sx * w->xpixel);
+	if (len > 0)
+		bufferevent_write(wp->event, buf, len);
+	log_debug("%s: %%%u %ux%u", __func__, wp->id, sx, sy);
 }
 
 int
@@ -1505,6 +1531,7 @@ window_pane_create(struct window *w, u_int sx, u_int sy, u_int hlimit)
 	wp->sy = sy;
 
 	wp->pipe_fd = -1;
+	wp->oob_fd = -1;
 
 	wp->control_bg = -1;
 	wp->control_fg = -1;
@@ -1685,6 +1712,14 @@ window_pane_destroy(struct window_pane *wp)
 		close(wp->pipe_fd);
 		wp->pipe_fd = -1;
 	}
+	if (wp->oob_event != NULL) {
+		bufferevent_free(wp->oob_event);
+		wp->oob_event = NULL;
+	}
+	if (wp->oob_fd != -1) {
+		close(wp->oob_fd);
+		wp->oob_fd = -1;
+	}
 
 	if (event_initialized(&wp->resize_timer))
 		event_del(&wp->resize_timer);
@@ -1730,6 +1765,7 @@ window_pane_read_callback(__unused struct bufferevent *bufev, void *data)
 	size_t				 new_size;
 	struct client			*c;
 
+	wp->pty_reads++;
 	if (wp->pipe_fd != -1) {
 		new_data = window_pane_get_new_data(wp, wpo, &new_size);
 		if (new_size > 0) {
@@ -1744,7 +1780,64 @@ window_pane_read_callback(__unused struct bufferevent *bufev, void *data)
 			control_write_output(c, wp);
 	}
 	input_parse_pane(wp);
-	bufferevent_disable(wp->event, EV_READ);
+	window_pane_set_read(wp, 0);
+}
+
+static void
+window_pane_oob_failopen(struct window_pane *wp, const char *why)
+{
+	log_debug("%%%u pane OOB channel failed (%s), pty only", wp->id, why);
+	bufferevent_free(wp->oob_event);
+	wp->oob_event = NULL;
+	close(wp->oob_fd);
+	wp->oob_fd = -1;
+	wp->oob_broken = 1;
+}
+
+/*
+ * R3T M2: channel bytes go straight to the parser. A bufferevent's input
+ * buffer is add-frozen so they cannot be merged into wp->event->input;
+ * ordering is still a single domain (one event loop, parse-on-arrival for
+ * both sources) and the shared read-gate below covers both fds. Known
+ * limitation: pipe-pane and control-mode fanout see only pty bytes.
+ */
+static void
+window_pane_oob_read_callback(__unused struct bufferevent *bufev, void *data)
+{
+	struct window_pane	*wp = data;
+	struct evbuffer		*in = wp->oob_event->input;
+	size_t			 len;
+
+	if ((len = EVBUFFER_LENGTH(in)) > 0) {
+		wp->oob_reads++;
+		wp->oob_bytes += len;
+		input_parse_buffer(wp, evbuffer_pullup(in, len), len);
+		evbuffer_drain(in, len);
+		window_pane_set_read(wp, 0);
+	}
+}
+
+static void
+window_pane_oob_error_callback(__unused struct bufferevent *bufev,
+    __unused short what, void *data)
+{
+	struct window_pane	*wp = data;
+
+	window_pane_oob_failopen(wp, "eof or error");
+}
+
+void
+window_pane_set_read(struct window_pane *wp, int on)
+{
+	if (on) {
+		bufferevent_enable(wp->event, EV_READ);
+		if (wp->oob_event != NULL)
+			bufferevent_enable(wp->oob_event, EV_READ);
+	} else {
+		bufferevent_disable(wp->event, EV_READ);
+		if (wp->oob_event != NULL)
+			bufferevent_disable(wp->oob_event, EV_READ);
+	}
 }
 
 static void
@@ -1772,6 +1865,23 @@ window_pane_set_event(struct window_pane *wp)
 	wp->ictx = input_init(wp, &wp->palette);
 
 	bufferevent_enable(wp->event, EV_READ|EV_WRITE);
+
+	/* R3T M2: respawn calls here again -- drop any previous channel. */
+	if (wp->oob_event != NULL) {
+		bufferevent_free(wp->oob_event);
+		wp->oob_event = NULL;
+	}
+	if (wp->oob_fd != -1) {
+		setblocking(wp->oob_fd, 0);
+		wp->oob_broken = 0;
+		wp->oob_event = bufferevent_new(wp->oob_fd,
+		    window_pane_oob_read_callback, NULL,
+		    window_pane_oob_error_callback, wp);
+		if (wp->oob_event == NULL)
+			fatalx("out of memory");
+		bufferevent_set_max_single_read(wp->oob_event, 65536);
+		bufferevent_enable(wp->oob_event, EV_READ);
+	}
 }
 
 void
