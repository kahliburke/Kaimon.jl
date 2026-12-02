# ── Tests Tab ─────────────────────────────────────────────────────────────────

function view_tests(m::KaimonModel, area::Rect, buf::Buffer)
    panes = split_layout(m.tests_layout, area)
    length(panes) < 2 && return

    # ── Top pane: test runs DataTable ──
    _sync_tests_table!(m)
    dt = m.tests_table
    if dt !== nothing
        dt.tick = m.tick
        render(dt, panes[1], buf)
    end

    # ── Bottom pane: results or raw output ──
    _view_test_detail(m, panes[2], buf)

    render_resize_handles!(buf, m.tests_layout)

    if m.test_session_picker_open
        _view_test_session_picker(m, area, buf)
    end
end

"""Build/update the test runs DataTable (newest first)."""
function _sync_tests_table!(m::KaimonModel)
    runs = m.test_runs
    n = length(runs)

    dt_hash = hash((n, m.selected_test_run, m.tick ÷ 4,
                     n > 0 ? (runs[end].status, runs[end].total_pass, length(runs[end].raw_output)) : nothing))
    old_dt = m.tests_table
    if old_dt !== nothing && m._tests_table_hash == dt_hash
        return
    end

    col_status = Any[]
    col_project = Any[]
    col_pass = Any[]
    col_fail = Any[]
    col_duration = Any[]
    row_styles = Style[]

    # Display newest first (reversed)
    display_sel = 0
    for (di, i) in enumerate(reverse(eachindex(runs)))
        run = runs[i]
        project_name = basename(run.project_path)
        elapsed = if run.finished_at !== nothing
            dt_s = Dates.value(run.finished_at - run.started_at) / 1000.0
            "$(round(dt_s, digits=1))s"
        else
            dt_s = Dates.value(now() - run.started_at) / 1000.0
            "$(round(dt_s, digits=0))s…"
        end

        status_span, rs = if run.status == RUN_RUNNING
            si = mod1(m.tick ÷ 3, length(SPINNER_BRAILLE))
            (Span("$(SPINNER_BRAILLE[si]) Running", tstyle(:accent)), tstyle(:accent))
        elseif run.status == RUN_PASSED
            (Span("✓ Passed", tstyle(:success)), tstyle(:success))
        elseif run.status == RUN_FAILED
            (Span("✗ Failed", tstyle(:error)), tstyle(:error))
        elseif run.status == RUN_ERROR
            (Span("! Error", tstyle(:error)), tstyle(:error))
        elseif run.status == RUN_CANCELLED
            (Span("- Cancelled", tstyle(:text_dim)), tstyle(:text_dim))
        else
            (Span("  Pending", tstyle(:text)), tstyle(:text))
        end

        push!(col_status, status_span)
        push!(col_project, isempty(run.profile) ? project_name : "$project_name · $(run.profile)")

        pass_str = run.total_pass > 0 ? string(run.total_pass) : ""
        fail_total = run.total_fail + run.total_error
        fail_str = fail_total > 0 ? string(fail_total) : ""
        push!(col_pass, run.total_pass > 0 ? Span(pass_str, tstyle(:success)) : "")
        push!(col_fail, fail_total > 0 ? Span(fail_str, tstyle(:error)) : "")
        push!(col_duration, elapsed)
        push!(row_styles, rs)
        if i == m.selected_test_run
            display_sel = di
        end
    end

    if isempty(col_status)
        msg = !isempty(m.test_status_msg) ? m.test_status_msg : "No test runs yet. Press [r] to run tests."
        push!(col_status, "")
        push!(col_project, Span(msg, tstyle(:text_dim)))
        push!(col_pass, "")
        push!(col_fail, "")
        push!(col_duration, "")
        push!(row_styles, tstyle(:text_dim))
        display_sel = 0
    end

    follow_str = m.test_follow ? "[F]ollow:on" : "[F]ollow:off"
    dt = DataTable(
        [
            DataColumn("Status", col_status; width=12),
            DataColumn("Project", col_project),
            DataColumn("Pass", col_pass; width=7),
            DataColumn("Fail", col_fail; width=7),
            DataColumn("Duration", col_duration; width=10),
        ];
        selected = display_sel,
        block = Block(
            title = "Test Runs ($n) [r]un [R]erun [x]cancel $follow_str",
            border_style = _pane_border(m, TAB_TESTS, 1),
            title_style = _pane_title(m, TAB_TESTS, 1),
        ),
        tick = m.tick,
        row_styles = row_styles,
    )
    m._tests_table_hash = dt_hash

    if old_dt !== nothing
        dt.last_content_area = old_dt.last_content_area
        dt.last_col_positions = old_dt.last_col_positions
        dt.last_widths = old_dt.last_widths
        dt.offset = old_dt.offset
        dt.col_widths = old_dt.col_widths
        dt.col_drag = old_dt.col_drag
        dt.col_drag_start_x = old_dt.col_drag_start_x
        dt.col_drag_start_w = old_dt.col_drag_start_w
    end
    m.tests_table = dt
end

"""Render the test detail view (results table or raw output)."""
function _view_test_detail(m::KaimonModel, area::Rect, buf::Buffer)
    sel = m.selected_test_run
    if sel < 1 || sel > length(m.test_runs)
        render(
            Block(
                title = "Results",
                border_style = _pane_border(m, TAB_TESTS, 2),
                title_style = _pane_title(m, TAB_TESTS, 2),
            ),
            area,
            buf,
        )
        return
    end

    run = m.test_runs[sel]
    mode_str = m.test_view_mode == :results ? "Results" : "Output"
    extra = m.test_view_mode == :results ? " [e]xpand [c]ollapse" : ""
    title = "$mode_str [o]toggle$extra"

    if m.test_view_mode == :output
        # Raw output scroll pane
        _view_test_raw_output(m, run, area, buf, title)
    else
        # Structured results view
        _view_test_results(m, run, area, buf, title)
    end
end

"""Build a collapsible TreeNode from a TestRun's results.

Returns a root node with testset hierarchy. Collapsed by default,
except nodes containing errors are auto-expanded. Failures are shown
as leaf nodes under a "Failures" child of root."""
function _make_result_node(r::TestResult)::TreeNode
    has_errors = r.fail_count > 0 || r.error_count > 0
    node_style = has_errors ? tstyle(:error, bold = true) : tstyle(:success, bold = true)
    counts = "$(r.pass_count)p"
    r.fail_count > 0 && (counts *= " $(r.fail_count)f")
    r.error_count > 0 && (counts *= " $(r.error_count)e")
    label = "$(r.name)  $counts"
    TreeNode(label; expanded = false, style = node_style)
end

"""Pre-order: parents appear before children (from Test Summary tables)."""
function _build_tree_preorder!(root::TreeNode, results::Vector{TestResult})
    stack = TreeNode[root]
    for r in results
        node = _make_result_node(r)
        target_level = r.depth + 1
        while length(stack) > target_level
            pop!(stack)
        end
        parent = stack[end]
        push!(parent.children, node)
        push!(stack, node)
    end
end

"""Post-order: children appear before parents (from TESTSET_DONE lines).
Each testset finishes after its children, so children are emitted first."""
function _build_tree_postorder!(root::TreeNode, results::Vector{TestResult})
    # pending_children[depth] = nodes at that depth waiting for a parent
    pending = Dict{Int,Vector{TreeNode}}()
    for r in results
        node = _make_result_node(r)
        # Claim any pending children at depth+1 as our children
        child_depth = r.depth + 1
        if haskey(pending, child_depth)
            append!(node.children, pending[child_depth])
            delete!(pending, child_depth)
        end
        # Add this node to pending at its depth
        pv = get!(Vector{TreeNode}, pending, r.depth)
        push!(pv, node)
    end
    # Remaining nodes at depth 0 are top-level results → attach to root
    if haskey(pending, 0)
        append!(root.children, pending[0])
    end
    # Any orphan nodes at higher depths (shouldn't happen, but safety)
    for d in sort(collect(keys(pending)))
        d == 0 && continue
        append!(root.children, pending[d])
    end
end

function _build_test_tree(run::TestRun)::TreeNode
    # Root label: status summary
    status_str = uppercase(string(run.status))[5:end]  # strip "RUN_"
    root_style = if run.status == RUN_PASSED
        tstyle(:success, bold = true)
    elseif run.status in (RUN_FAILED, RUN_ERROR)
        tstyle(:error, bold = true)
    elseif run.status == RUN_RUNNING
        tstyle(:accent, bold = true)
    else
        tstyle(:text_dim)
    end
    counts_str =
        if run.status == RUN_RUNNING && run.total_pass == 0 && !isempty(run.results)
            "$(length(run.results)) testsets completed"
        else
            "Pass:$(run.total_pass) Fail:$(run.total_fail) Error:$(run.total_error)"
        end
    root = TreeNode("$status_str  $counts_str"; expanded = true, style = root_style)

    # Build testset hierarchy from results.
    # TESTSET_DONE arrives in post-order (children before parents), while
    # Test Summary tables arrive in pre-order (parents before children).
    # Detect: if the first result has higher depth than any later result's
    # minimum, it's post-order. Also, if depth-0 result is last, it's post-order.
    if !isempty(run.results)
        is_postorder = if length(run.results) >= 2
            # Post-order: first result depth > 0 (leaves first), or
            # first result depth >= second (not descending from root)
            run.results[1].depth > 0 || run.results[1].depth > run.results[2].depth
        else
            false  # single result, order doesn't matter
        end

        if is_postorder
            _build_tree_postorder!(root, run.results)
        else
            _build_tree_preorder!(root, run.results)
        end
    end

    # Add failure detail nodes under a "Failures" group
    if !isempty(run.failures)
        fail_group = TreeNode(
            "Failures ($(length(run.failures)))";
            expanded = true,
            style = tstyle(:error, bold = true),
        )
        for (i, f) in enumerate(run.failures)
            loc = "$(f.file):$(f.line)"
            detail = isempty(f.expression) ? loc : "$loc — $(f.expression)"
            loc_url = editor_file_url(f.file; line=f.line)
            node_style = if isempty(loc_url)
                tstyle(:error, bold = true)
            else
                tstyle(:error, bold = true, underline = true, hyperlink = loc_url)
            end
            push!(
                fail_group.children,
                TreeNode(
                    "$i) $detail";
                    expanded = false,
                    style = node_style,
                ),
            )
        end
        push!(root.children, fail_group)
    end

    # If running and no results yet, add progress indicator
    if run.status == RUN_RUNNING && isempty(run.results)
        n_lines = length(run.raw_output)
        push!(
            root.children,
            TreeNode(
                "Running... ($n_lines lines of output)";
                expanded = false,
                style = tstyle(:accent),
            ),
        )
    end

    # Auto-expand nodes that contain errors (walk tree, expand ancestors of error nodes)
    _auto_expand_errors!(root)

    # For passing runs, expand first level so testset breakdown is visible
    if run.status == RUN_PASSED
        for child in root.children
            child.expanded = true
        end
    end

    # Dim leaf nodes so branches (with ▾/▸) stand out
    _style_leaves!(root)

    root
end

"""Dim leaf nodes to visually distinguish them from expandable branches."""
function _style_leaves!(node::TreeNode)
    for child in node.children
        if isempty(child.children)
            # Leaf: use dimmed version of current style
            s = child.style
            child.style = Style(fg=s.fg, dim=true, bold=false,
                                italic=s.italic, underline=s.underline)
        else
            _style_leaves!(child)
        end
    end
end

"""Recursively expand nodes that have error descendants."""
function _auto_expand_errors!(node::TreeNode)::Bool
    if isempty(node.children)
        # Leaf: check if it's an error node (style matches error)
        return node.style == tstyle(:error)
    end
    has_error_child = false
    for child in node.children
        if _auto_expand_errors!(child)
            has_error_child = true
        end
    end
    if has_error_child
        node.expanded = true
    end
    has_error_child || node.style == tstyle(:error)
end

"""Render structured test results in a ScrollPane with tree rendering callback."""
function _view_test_results(
    m::KaimonModel,
    run::TestRun,
    area::Rect,
    buf::Buffer,
    title::String,
)
    # Build/rebuild tree when output changes
    cur_len = length(run.raw_output) + length(run.results)
    if m._test_tree_root === nothing || m._test_tree_synced != cur_len
        m._test_tree_root = _build_test_tree(run)
        m._test_tree_flat = _flatten_tree(m._test_tree_root)
        m._test_tree_selected = clamp(m._test_tree_selected, 1, max(1, length(m._test_tree_flat)))
        m._test_tree_synced = cur_len
    end

    flat = m._test_tree_flat
    total = length(flat)

    if m.test_results_pane === nothing
        m.test_results_pane = ScrollPane(
            (buf2, ta, off) -> _render_tree_rows!(buf2, ta, off, m),
            total;
            block = Block(
                title = title,
                border_style = _pane_border(m, TAB_TESTS, 2),
                title_style = _pane_title(m, TAB_TESTS, 2),
            ),
            show_scrollbar = true,
            following = false,
        )
    else
        sp = m.test_results_pane
        # Update render callback + total (callback captures m, always reads latest state)
        sp.content = (
            (buf2, ta, off) -> _render_tree_rows!(buf2, ta, off, m),
            total,
        )
        sp.block = Block(
            title = title,
            border_style = _pane_border(m, TAB_TESTS, 2),
            title_style = _pane_title(m, TAB_TESTS, 2),
        )
    end

    render(m.test_results_pane, area, buf)
end

# ── Tree flattening (local, avoids unexported Tachikoma internals) ────────

struct TreeFlatRow
    label::String
    depth::Int
    is_last::Bool
    parent_lasts::Vector{Bool}
    has_children::Bool
    expanded::Bool
    style::Style
    node::TreeNode
end

function _flatten_tree(root::TreeNode)::Vector{TreeFlatRow}
    rows = TreeFlatRow[]
    _flatten_node!(rows, root, 0, true, Bool[])
    rows
end

function _flatten_node!(rows, node, depth, is_last, parent_lasts)
    push!(rows, TreeFlatRow(
        node.label, depth, is_last, copy(parent_lasts),
        !isempty(node.children), node.expanded, node.style, node))
    if node.expanded
        new_lasts = vcat(parent_lasts, is_last)
        for (i, child) in enumerate(node.children)
            _flatten_node!(rows, child, depth + 1,
                           i == length(node.children), new_lasts)
        end
    end
end

# ── Render callback for ScrollPane ────────────────────────────────────────

const _TREE_INDENT = 2

function _render_tree_rows!(buf::Buffer, text_area::Rect, offset::Int, m::KaimonModel)
    flat = m._test_tree_flat
    sel = m._test_tree_selected
    conn_style = tstyle(:primary)
    sel_style = tstyle(:accent, bold=true)
    visible_h = text_area.height
    max_cx = right(text_area)
    n = length(flat)

    for i in 1:visible_h
        idx = offset + i
        idx > n && break
        row = flat[idx]
        y = text_area.y + i - 1
        cx = text_area.x

        # Tree connectors
        if row.depth > 0
            for d in 1:(row.depth - 1)
                if cx <= max_cx && d <= length(row.parent_lasts) && !row.parent_lasts[d]
                    set_char!(buf, cx, y, '│', conn_style)
                end
                cx += _TREE_INDENT
            end
            connector = row.is_last ? '└' : '├'
            cx <= max_cx && set_char!(buf, cx, y, connector, conn_style)
            cx += 1
            cx <= max_cx && set_char!(buf, cx, y, '─', conn_style)
            cx += 1
        end

        # Expand/collapse indicator
        if row.has_children && cx <= max_cx
            indicator = row.expanded ? '▾' : '▸'
            set_char!(buf, cx, y, indicator, conn_style)
            cx += 1
        end

        # Label with selection highlight
        cx > max_cx && continue
        style = (sel == idx) ? sel_style : row.style
        if sel == idx
            set_char!(buf, cx, y, ' ', style)
            cx += 1
        end
        set_string!(buf, cx, y, row.label, style; max_x=max_cx)
    end
end

# ── Scroll offset management ─────────────────────────────────────────────

function _scroll_tree_to_selected!(m::KaimonModel)
    sp = m.test_results_pane
    sp === nothing && return
    sel = m._test_tree_selected
    sel < 1 && return
    visible_h = max(1, sp.last_area.height)
    visible_h < 1 && return
    if sel - 1 < sp.offset
        sp.offset = sel - 1
    elseif sel > sp.offset + visible_h
        sp.offset = sel - visible_h
    end
end

# ── Tree keyboard navigation ─────────────────────────────────────────────

function _handle_tree_nav_key!(m::KaimonModel, evt::KeyEvent)
    flat = m._test_tree_flat
    n = length(flat)
    n == 0 && return
    prev_sel = m._test_tree_selected

    if evt.key == :up
        m._test_tree_selected = m._test_tree_selected > 1 ? m._test_tree_selected - 1 : n
    elseif evt.key == :down
        m._test_tree_selected = m._test_tree_selected < n ? m._test_tree_selected + 1 : 1
    elseif evt.key == :home
        m._test_tree_selected = 1
    elseif evt.key == :end_key
        m._test_tree_selected = n
    elseif evt.key == :pageup
        sp = m.test_results_pane
        page = sp !== nothing ? max(1, sp.last_area.height) : 10
        m._test_tree_selected = max(1, m._test_tree_selected - page)
    elseif evt.key == :pagedown
        sp = m.test_results_pane
        page = sp !== nothing ? max(1, sp.last_area.height) : 10
        m._test_tree_selected = min(n, m._test_tree_selected + page)
    elseif evt.key == :left
        sel = m._test_tree_selected
        if sel >= 1 && sel <= n
            row = flat[sel]
            if row.has_children && row.expanded
                row.node.expanded = false
                _reflatten_tree!(m)
            elseif row.depth > 0
                target_depth = row.depth - 1
                for j in (sel - 1):-1:1
                    if flat[j].depth == target_depth
                        m._test_tree_selected = j
                        break
                    end
                end
            end
        end
    elseif evt.key == :right
        sel = m._test_tree_selected
        if sel >= 1 && sel <= n
            row = flat[sel]
            if row.has_children && !row.expanded
                row.node.expanded = true
                _reflatten_tree!(m)
            elseif row.has_children && row.expanded && sel < n
                m._test_tree_selected += 1
            end
        end
    elseif evt.key == :enter || (evt.key == :char && evt.char == ' ')
        sel = m._test_tree_selected
        if sel >= 1 && sel <= n
            row = flat[sel]
            if row.has_children
                row.node.expanded = !row.node.expanded
                _reflatten_tree!(m)
            end
        end
    end

    # Scroll to keep selection visible when it changed
    m._test_tree_selected != prev_sel && _scroll_tree_to_selected!(m)
end

function _reflatten_tree!(m::KaimonModel)
    m._test_tree_root === nothing && return
    m._test_tree_flat = _flatten_tree(m._test_tree_root)
    m._test_tree_selected = clamp(m._test_tree_selected, 1, max(1, length(m._test_tree_flat)))
    sp = m.test_results_pane
    sp !== nothing && set_total!(sp, length(m._test_tree_flat))
end

# ── Tree mouse click handling ─────────────────────────────────────────────

function _handle_tree_click!(m::KaimonModel, evt::MouseEvent)
    sp = m.test_results_pane
    sp === nothing && return
    evt.button == mouse_left && evt.action == mouse_press || return
    Base.contains(sp.last_area, evt.x, evt.y) || return

    row_idx = sp.offset + (evt.y - sp.last_area.y) + 1
    flat = m._test_tree_flat
    (row_idx < 1 || row_idx > length(flat)) && return

    if m._test_tree_selected == row_idx
        # Click on same row → toggle expand/collapse
        row = flat[row_idx]
        if row.has_children
            row.node.expanded = !row.node.expanded
            _reflatten_tree!(m)
        end
    else
        m._test_tree_selected = row_idx
        _scroll_tree_to_selected!(m)
    end
end

"""Render raw test output in a ScrollPane."""
function _view_test_raw_output(
    m::KaimonModel,
    run::TestRun,
    area::Rect,
    buf::Buffer,
    title::String,
)
    if m.test_output_pane === nothing || m._test_output_synced == 0
        lines = Vector{Span}[]
        for raw_line in run.raw_output
            line = raw_line
            style = if startswith(line, "TEST_RUNNER:")
                tstyle(:accent)
            elseif contains(line, "Error") ||
                   contains(line, "FAILED") ||
                   contains(line, "FAIL")
                tstyle(:error)
            elseif contains(line, "Pass") || contains(line, "PASSED")
                tstyle(:success)
            else
                tstyle(:text)
            end
            push!(lines, [Span(line, style)])
        end

        m.test_output_pane = ScrollPane(
            lines;
            following = run.status == RUN_RUNNING,
            reverse = false,
            block = Block(
                title = title,
                border_style = _pane_border(m, TAB_TESTS, 2),
                title_style = _pane_title(m, TAB_TESTS, 2),
            ),
            show_scrollbar = true,
        )
        m._test_output_synced = length(run.raw_output)
    else
        # New output — append to pane
        if length(run.raw_output) > m._test_output_synced
            pane = m.test_output_pane
            if pane !== nothing
                for i = (m._test_output_synced+1):length(run.raw_output)
                    line = run.raw_output[i]
                    style = if contains(line, "Error") || contains(line, "FAIL")
                        tstyle(:error)
                    elseif contains(line, "Pass")
                        tstyle(:success)
                    else
                        tstyle(:text)
                    end
                    push_line!(pane, [Span(line, style)])
                end
                m._test_output_synced = length(run.raw_output)
            end
        end
    end

    m.test_output_pane !== nothing && render(m.test_output_pane, area, buf)
end

"""Handle char keys on the Tests tab."""
function _handle_tests_key!(m::KaimonModel, evt::KeyEvent)
    @match evt.char begin
        'r' => _start_test_run_from_tui!(m)
        'R' => _rerun_selected_test_run!(m)
        'o' => begin
            m.test_view_mode = m.test_view_mode == :results ? :output : :results
            _reset_test_panes!(m)
        end
        'F' => (m.test_follow = !m.test_follow)
        'x' => begin
            sel = m.selected_test_run
            if sel >= 1 && sel <= length(m.test_runs)
                run = m.test_runs[sel]
                run.status == RUN_RUNNING && cancel_test_run!(run)
            end
        end
        ' ' => begin
            # Space toggles expand/collapse in tree view
            fp = get(m.focused_pane, 5, 1)
            if fp == 2 && m.test_view_mode == :results
                _handle_tree_nav_key!(m, evt)
            end
        end
        'e' => begin
            # Expand all nodes in tree view
            if m.test_view_mode == :results && m._test_tree_root !== nothing
                _set_expanded_all!(m._test_tree_root, true)
                _reflatten_tree!(m)
            end
        end
        'c' => begin
            # Collapse all nodes in tree view (except root)
            if m.test_view_mode == :results && m._test_tree_root !== nothing
                _set_expanded_all!(m._test_tree_root, false)
                m._test_tree_root.expanded = true  # keep root open
                _reflatten_tree!(m)
            end
        end
        _ => nothing
    end
end

"""Recursively set expanded state on all nodes."""
function _set_expanded_all!(node::TreeNode, expanded::Bool)
    node.expanded = expanded
    for child in node.children
        _set_expanded_all!(child, expanded)
    end
end

"""Handle escape on the Tests tab — cancel running test."""
function _handle_tests_escape!(m::KaimonModel)
    sel = m.selected_test_run
    if sel >= 1 && sel <= length(m.test_runs)
        run = m.test_runs[sel]
        if run.status == RUN_RUNNING
            cancel_test_run!(run)
            return
        end
    end
    # If no running test, do nothing (don't quit)
end

"""Start a test run from the TUI. With more than one connected session that has tests, or a
project that defines test profiles, a picker offers each session's default run and each of its
profiles."""
function _start_test_run_from_tui!(m::KaimonModel)
    mgr = m.conn_mgr
    conns = mgr !== nothing ? connected_sessions(mgr) : REPLConnection[]

    if isempty(conns)
        m.test_status_msg = "No gate sessions connected — run KaimonGate.serve() in a Julia REPL first"
        return
    end

    testable = filter(conns) do conn
        !isempty(conn.project_path) &&
            isfile(joinpath(conn.project_path, "test", "runtests.jl"))
    end

    if isempty(testable)
        names = join([isempty(c.display_name) ? c.name : c.display_name for c in conns], ", ")
        m.test_status_msg = "No test/runtests.jl found in connected sessions ($names)"
        return
    end

    items = _test_run_choices(testable)
    m.test_status_msg = ""
    if length(items) == 1
        _launch_test_run!(m, items[1].project_path; profile = items[1].profile)
        return
    end
    m.test_session_picker_items = items
    m.test_session_picker_selected = 1
    m.test_session_picker_open = true
end

"""One choice per session for its default run, then one per test profile its project defines."""
function _test_run_choices(conns)
    items = @NamedTuple{label::String, project_path::String, profile::String}[]
    for c in conns
        label = isempty(c.display_name) ? c.name : c.display_name
        push!(items, (label = label, project_path = c.project_path, profile = ""))
        _, profiles = load_test_profiles(c.project_path)
        for name in sort!(collect(keys(profiles)))
            push!(items, (label = "$label · $name", project_path = c.project_path, profile = name))
        end
    end
    return items
end

"""Launch a test run for the given project path, under the named test profile (`""` for the
project's `[test]` defaults)."""
function _launch_test_run!(m::KaimonModel, project_path::String; profile::String = "",
                           pattern::String = "", coverage::Bool = false)
    p = resolve_test_profile(project_path, profile)
    if p isa String
        m.test_status_msg = p
        _push_log!(:warn, p)
        return
    end
    run = spawn_test_run(project_path; pattern, coverage, profile = p)
    push!(m.test_runs, run)
    m.selected_test_run = length(m.test_runs)
    _reset_test_panes!(m)
end

"""Run the selected run again: same project, pattern, coverage and profile."""
function _rerun_selected_test_run!(m::KaimonModel)
    sel = m.selected_test_run
    (sel >= 1 && sel <= length(m.test_runs)) || return
    r = m.test_runs[sel]
    _launch_test_run!(m, r.project_path; profile = r.profile, pattern = r.pattern,
                      coverage = r.coverage)
end

"""Handle key input inside the session picker dialog."""
function _handle_test_picker_key!(m::KaimonModel, evt::KeyEvent)
    n = length(m.test_session_picker_items)
    @match evt.key begin
        :escape => (m.test_session_picker_open = false)
        :up => begin
            m.test_session_picker_selected =
                m.test_session_picker_selected <= 1 ? n : m.test_session_picker_selected - 1
        end
        :down => begin
            m.test_session_picker_selected =
                m.test_session_picker_selected >= n ? 1 : m.test_session_picker_selected + 1
        end
        :enter => begin
            sel = clamp(m.test_session_picker_selected, 1, n)
            item = m.test_session_picker_items[sel]
            m.test_session_picker_open = false
            _launch_test_run!(m, item.project_path; profile = item.profile)
        end
        _ => nothing
    end
end

"""Render the session picker dialog as a centered overlay."""
function _view_test_session_picker(m::KaimonModel, area::Rect, buf::Buffer)
    _dim_area!(buf, area)

    items = m.test_session_picker_items
    n = length(items)
    h = min(n + 6, area.height - 4)
    w = min(60, area.width - 4)
    rect = center(area, w, h)

    border_s = tstyle(:accent, bold = true)
    inner = if animations_enabled()
        border_shimmer!(buf, rect, border_s.fg, m.tick; box = BOX_HEAVY, intensity = 0.12)
        title = "Choose Test Run"
        rect.width > length(title) + 4 &&
            set_string!(buf, rect.x + 2, rect.y, title, border_s)
        Rect(rect.x + 1, rect.y + 1, max(0, rect.width - 2), max(0, rect.height - 2))
    else
        render(
            Block(
                title = "Choose Test Run",
                border_style = border_s,
                title_style = border_s,
                box = BOX_HEAVY,
            ),
            rect,
            buf,
        )
    end
    inner.width < 4 && return

    for row = inner.y:bottom(inner)
        for col = inner.x:right(inner)
            set_char!(buf, col, row, ' ', Style(bg=Tachikoma.theme().bg))
        end
    end

    y = inner.y
    x = inner.x + 1
    max_y = bottom(inner)
    max_w = inner.width - 2

    set_string!(buf, x, y, "Select a session, or one of its test profiles:", tstyle(:text_dim))
    y += 1
    y <= max_y && (set_string!(buf, x, y, "─"^min(max_w, 56), tstyle(:border)); y += 1)

    for (i, item) in enumerate(items)
        y > max_y - 2 && break
        is_sel = i == m.test_session_picker_selected
        prefix = is_sel ? "▶ " : "  "
        label = prefix * item.label
        proj = basename(item.project_path)
        style = is_sel ? tstyle(:accent, bold = true) : tstyle(:text)
        set_string!(buf, x, y, rpad(label, min(max_w - length(proj) - 2, max_w)), style)
        if length(label) + length(proj) + 2 <= max_w
            set_string!(buf, x + max_w - length(proj), y, proj, tstyle(:text_dim))
        end
        y += 1
    end

    y += 1
    y <= max_y && set_string!(
        buf,
        x,
        y,
        "↑↓ navigate   Enter confirm   Esc cancel",
        tstyle(:text_dim),
    )
end
