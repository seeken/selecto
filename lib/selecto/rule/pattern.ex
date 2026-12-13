defmodule Selecto.Rule.Pattern do
  @moduledoc false

  import Bitwise

  alias Selecto.Rule.Budget

  defmodule Invalid do
    @moduledoc false
    defexception message: "invalid portable ASCII pattern"
  end

  @states 512
  @max_dfa_states 254
  @dead_state 255
  @escaped ~c"\\.[]{}()|?*+-^$"

  defstruct [
    :states,
    :start,
    :finish,
    :state_count,
    :dfa_full,
    :accept_full,
    :dfa_search,
    :accept_search,
    :nfa_start_mask,
    :nfa_finish_bit,
    :nfa_pred_states
  ]

  def compile(source), do: compile(source, :both)

  def compile(source, mode)
      when is_binary(source) and byte_size(source) in 1..256 and mode in ["full", "search", :both] do
    if not ascii_binary?(source), do: invalid()
    {ast, []} = alternate(:binary.bin_to_list(source), 0)
    {{start, finish}, {states, count}} = build(ast, {%{}, 0})

    {start_mask, finish_bit, pred_states} = prepare_bitmask_nfa(states, count, start, finish)

    {dfa_full, accept_full} =
      if mode in ["full", :both] do
        build_dfa(start_mask, finish_bit, pred_states, false)
      else
        {nil, nil}
      end

    {dfa_search, accept_search} =
      if mode in ["search", :both] do
        build_dfa(start_mask, finish_bit, pred_states, true)
      else
        {nil, nil}
      end

    {:ok,
     %__MODULE__{
       states: states,
       start: start,
       finish: finish,
       state_count: count,
       dfa_full: dfa_full,
       accept_full: accept_full,
       dfa_search: dfa_search,
       accept_search: accept_search,
       nfa_start_mask: start_mask,
       nfa_finish_bit: finish_bit,
       nfa_pred_states: pred_states
     }}
  rescue
    Budget.Limit -> {:error, :evaluation_limit}
    _error in [Invalid, MatchError] -> {:error, :invalid_text_pattern}
  end

  def compile(_source, _mode), do: {:error, :invalid_text_pattern}

  def matches?(%__MODULE__{} = pattern, text, mode, budget) when mode in ["full", "search"] do
    Budget.pattern_text(text, budget)
    Budget.spend(budget, pattern.state_count * (byte_size(text) + 1))
    match_unchecked?(pattern, text, mode)
  end

  @doc false
  def match_unchecked?(%__MODULE__{dfa_full: dfa, accept_full: accept}, text, "full")
      when is_binary(dfa) do
    run_dfa_full(text, 0, dfa, accept)
  end

  def match_unchecked?(%__MODULE__{dfa_search: dfa, accept_search: accept}, text, "search")
      when is_binary(dfa) do
    if :binary.at(accept, 0) == 1 do
      true
    else
      run_dfa_search(text, 0, dfa, accept)
    end
  end

  def match_unchecked?(%__MODULE__{} = pattern, text, mode) do
    search? = mode == "search"
    start_mask = pattern.nfa_start_mask
    finish_bit = pattern.nfa_finish_bit

    if search? and (start_mask &&& finish_bit) != 0 do
      true
    else
      run_nfa(text, start_mask, start_mask, finish_bit, pattern.nfa_pred_states, search?)
    end
  end

  defp run_dfa_full(<<b, rest::binary>>, state, dfa, accept) when b < 128 do
    case :binary.at(dfa, state * 129 + b) do
      @dead_state -> false
      next -> run_dfa_full(rest, next, dfa, accept)
    end
  end

  defp run_dfa_full(<<_cp::utf8, rest::binary>>, state, dfa, accept) do
    case :binary.at(dfa, state * 129 + 128) do
      @dead_state -> false
      next -> run_dfa_full(rest, next, dfa, accept)
    end
  end

  defp run_dfa_full(<<>>, state, _dfa, accept), do: :binary.at(accept, state) == 1
  defp run_dfa_full(_invalid, _state, _dfa, _accept), do: false

  defp run_dfa_search(<<b, rest::binary>>, state, dfa, accept) when b < 128 do
    next = :binary.at(dfa, state * 129 + b)

    if :binary.at(accept, next) == 1 do
      true
    else
      run_dfa_search(rest, next, dfa, accept)
    end
  end

  defp run_dfa_search(<<_cp::utf8, rest::binary>>, state, dfa, accept) do
    next = :binary.at(dfa, state * 129 + 128)

    if :binary.at(accept, next) == 1 do
      true
    else
      run_dfa_search(rest, next, dfa, accept)
    end
  end

  defp run_dfa_search(<<>>, state, _dfa, accept), do: :binary.at(accept, state) == 1
  defp run_dfa_search(_invalid, _state, _dfa, _accept), do: false

  defp run_nfa(<<>>, current, _start_mask, finish_bit, _pred_states, _search?) do
    (current &&& finish_bit) != 0
  end

  defp run_nfa(<<b, rest::binary>>, current, start_mask, finish_bit, pred_states, search?)
       when b < 128 do
    next = step_nfa(current, b, pred_states, if(search?, do: start_mask, else: 0))

    cond do
      search? and (next &&& finish_bit) != 0 -> true
      next == 0 -> false
      true -> run_nfa(rest, next, start_mask, finish_bit, pred_states, search?)
    end
  end

  defp run_nfa(<<_cp::utf8, rest::binary>>, current, start_mask, finish_bit, pred_states, search?) do
    next = step_nfa(current, 128, pred_states, if(search?, do: start_mask, else: 0))

    cond do
      search? and (next &&& finish_bit) != 0 -> true
      next == 0 -> false
      true -> run_nfa(rest, next, start_mask, finish_bit, pred_states, search?)
    end
  end

  defp run_nfa(_invalid, _current, _start_mask, _finish_bit, _pred_states, _search?), do: false

  defp step_nfa(current, sym, pred_states, init) do
    Enum.reduce(pred_states, init, fn {bit, sym_bin, target_mask}, acc ->
      if (current &&& bit) != 0 and :binary.at(sym_bin, sym) == 1 do
        acc ||| target_mask
      else
        acc
      end
    end)
  end

  defp prepare_bitmask_nfa(states, count, start, finish) do
    eps_closures =
      for s <- 0..(count - 1) do
        compute_eps_closure(states, [s], 1 <<< s)
      end
      |> List.to_tuple()

    pred_states =
      for s <- 0..(count - 1),
          {predicate, edges} = Map.fetch!(states, s),
          predicate != nil do
        target_mask =
          Enum.reduce(edges, 0, fn target, acc ->
            acc ||| elem(eps_closures, target)
          end)

        sym_bin = build_symbol_bitmap(predicate)
        {1 <<< s, sym_bin, target_mask}
      end

    {elem(eps_closures, start), 1 <<< finish, pred_states}
  end

  defp compute_eps_closure(_states, [], visited), do: visited

  defp compute_eps_closure(states, [index | tail], visited) do
    case Map.fetch!(states, index) do
      {nil, edges} ->
        {pending, visited} =
          Enum.reduce(edges, {tail, visited}, fn target, {pending, visited} ->
            bit = 1 <<< target

            if (visited &&& bit) != 0 do
              {pending, visited}
            else
              {[target | pending], visited ||| bit}
            end
          end)

        compute_eps_closure(states, pending, visited)

      {_predicate, _edges} ->
        compute_eps_closure(states, tail, visited)
    end
  end

  defp build_symbol_bitmap(predicate) do
    for sym <- 0..128, into: <<>> do
      if accepts_sym?(predicate, sym), do: <<1>>, else: <<0>>
    end
  end

  defp accepts_sym?({:literal, expected}, sym), do: sym == expected
  defp accepts_sym?(:dot, sym), do: sym != ?\n

  defp accepts_sym?({:class, negate?, parts}, sym) do
    negate? != Enum.any?(parts, &class_member?(&1, sym))
  end

  defp build_dfa(start_mask, finish_bit, pred_states, search?) do
    state_map = %{start_mask => 0}
    queue = :queue.from_list([{0, start_mask}])
    base = if search?, do: start_mask, else: 0

    case expand_dfa(queue, state_map, 1, finish_bit, pred_states, base, [], []) do
      {:ok, rows_rev, accepts_rev} ->
        dfa_bin = rows_rev |> Enum.reverse() |> IO.iodata_to_binary()
        accept_bin = accepts_rev |> Enum.reverse() |> IO.iodata_to_binary()
        {dfa_bin, accept_bin}

      :overflow ->
        {nil, nil}
    end
  end

  defp expand_dfa(queue, state_map, next_id, finish_bit, pred_states, base, rows_rev, accepts_rev) do
    case :queue.out(queue) do
      {:empty, _} ->
        {:ok, rows_rev, accepts_rev}

      {{:value, {_id, cur_mask}}, queue} ->
        accept_byte = if (cur_mask &&& finish_bit) != 0, do: 1, else: 0
        active = Enum.filter(pred_states, fn {bit, _, _} -> (cur_mask &&& bit) != 0 end)

        case build_dfa_row(0, active, base, state_map, next_id, queue, []) do
          {:ok, row_bytes, state_map, next_id, queue} ->
            expand_dfa(
              queue,
              state_map,
              next_id,
              finish_bit,
              pred_states,
              base,
              [row_bytes | rows_rev],
              [accept_byte | accepts_rev]
            )

          :overflow ->
            :overflow
        end
    end
  end

  defp build_dfa_row(129, _active, _base, state_map, next_id, queue, row_rev) do
    {:ok, Enum.reverse(row_rev), state_map, next_id, queue}
  end

  defp build_dfa_row(sym, active, base, state_map, next_id, queue, row_rev) do
    nxt_mask =
      Enum.reduce(active, base, fn {_bit, sym_bin, target_mask}, acc ->
        if :binary.at(sym_bin, sym) == 1, do: acc ||| target_mask, else: acc
      end)

    if nxt_mask == 0 do
      build_dfa_row(sym + 1, active, base, state_map, next_id, queue, [@dead_state | row_rev])
    else
      case Map.fetch(state_map, nxt_mask) do
        {:ok, target_id} ->
          build_dfa_row(sym + 1, active, base, state_map, next_id, queue, [target_id | row_rev])

        :error ->
          if next_id >= @max_dfa_states do
            :overflow
          else
            state_map = Map.put(state_map, nxt_mask, next_id)
            queue = :queue.in({next_id, nxt_mask}, queue)

            build_dfa_row(
              sym + 1,
              active,
              base,
              state_map,
              next_id + 1,
              queue,
              [next_id | row_rev]
            )
          end
      end
    end
  end

  defp ascii_binary?(<<>>), do: true
  defp ascii_binary?(<<b, rest::binary>>) when b < 128, do: ascii_binary?(rest)
  defp ascii_binary?(_), do: false

  defp class_member?({:range, left, right}, scalar), do: scalar >= left and scalar <= right
  defp class_member?({:literal, value}, scalar), do: scalar == value
  defp class_member?({:set, kind, negate?}, scalar), do: negate? != set_member?(kind, scalar)
  defp set_member?(:digit, scalar), do: scalar >= ?0 and scalar <= ?9

  defp set_member?(:word, scalar),
    do:
      (scalar >= ?a and scalar <= ?z) or (scalar >= ?A and scalar <= ?Z) or
        (scalar >= ?0 and scalar <= ?9) or scalar == ?_

  defp set_member?(:space, scalar), do: scalar == ?\s or (scalar >= ?\t and scalar <= ?\r)

  defp alternate(bytes, depth) do
    if depth > 16, do: Budget.refuse()
    {first, rest} = sequence(bytes, depth, [])
    choices(rest, depth, [first])
  end

  defp choices([?| | tail], depth, choices) do
    {child, rest} = sequence(tail, depth, [])
    choices(rest, depth, [child | choices])
  end

  defp choices(rest, _depth, [single]), do: {single, rest}
  defp choices(rest, _depth, choices), do: {{:alternate, Enum.reverse(choices)}, rest}

  defp sequence([head | _] = rest, _depth, nodes) when head in [?), ?|],
    do: {{:sequence, Enum.reverse(nodes)}, rest}

  defp sequence([], _depth, nodes), do: {{:sequence, Enum.reverse(nodes)}, []}

  defp sequence(bytes, depth, nodes) do
    {node, rest} = atom(bytes, depth)
    {node, rest} = repeat(node, rest)
    sequence(rest, depth, [node | nodes])
  end

  defp atom([?( | rest], depth) do
    {node, tail} = alternate(rest, depth + 1)

    case tail do
      [?) | rest] -> {node, rest}
      _ -> invalid()
    end
  end

  defp atom([?[ | rest], _depth) do
    {negate?, rest} = if match?([?^ | _], rest), do: {true, tl(rest)}, else: {false, rest}
    {parts, rest} = character_class(rest, [], true)
    {{:char, {:class, negate?, parts}}, rest}
  end

  defp atom([?\\ | rest], _depth) do
    {predicate, rest} = escape(rest)
    {{:char, {:class, false, [predicate]}}, rest}
  end

  defp atom([?. | rest], _depth), do: {{:char, :dot}, rest}

  defp atom([literal | rest], _depth) do
    if literal in ~c"^$?*+{}])", do: invalid()
    {{:char, {:literal, literal}}, rest}
  end

  defp repeat(node, [quantifier | rest]) when quantifier in [?*, ?+, ??],
    do:
      {{:repeat, node, if(quantifier == ?+, do: 1, else: 0),
        if(quantifier == ??, do: 1, else: :infinity)}, rest}

  defp repeat(node, [?{ | rest]) do
    {minimum, rest} = integer(rest, 0, false)

    {maximum, rest} =
      case rest do
        [?,, ?} | _] -> {:infinity, tl(rest)}
        [?, | rest] -> integer(rest, 0, false)
        _ -> {minimum, rest}
      end

    case rest do
      [?} | rest] ->
        if maximum != :infinity and maximum < minimum, do: invalid()
        {{:repeat, node, minimum, maximum}, rest}

      _ ->
        invalid()
    end
  end

  defp repeat(node, rest), do: {node, rest}

  defp integer([digit | tail], current, _seen?) when digit in ?0..?9 do
    current = current * 10 + digit - ?0
    if current > @states, do: Budget.refuse()
    integer(tail, current, true)
  end

  defp integer(rest, current, true), do: {current, rest}
  defp integer(_rest, _current, false), do: invalid()

  defp character_class([?] | tail], parts, false) when parts != [],
    do: {Enum.reverse(parts), tail}

  defp character_class(bytes, parts, _first?) do
    if bytes == [] or match?([?&, ?& | _], bytes), do: invalid()
    {part, rest} = class_part(bytes)

    {part, rest} =
      case {part, rest} do
        {{:literal, left}, [?-, right | tail]} when right != ?] ->
          {last, tail} = class_part([right | tail])

          case last do
            {:literal, right} when right >= left -> {{:range, left, right}, tail}
            _ -> invalid()
          end

        {{:set, _kind, _negate?}, [?-, right | _]} when right != ?] ->
          invalid()

        _ ->
          {part, rest}
      end

    character_class(rest, [part | parts], false)
  end

  defp class_part([?[, ?: | _]), do: invalid()
  defp class_part([?\\ | rest]), do: escape(rest)
  defp class_part([literal | rest]), do: {{:literal, literal}, rest}
  defp class_part([]), do: invalid()

  defp escape([escaped | rest]) when escaped in @escaped, do: {{:literal, escaped}, rest}
  defp escape([?t | rest]), do: {{:literal, ?\t}, rest}
  defp escape([?r | rest]), do: {{:literal, ?\r}, rest}
  defp escape([?n | rest]), do: {{:literal, ?\n}, rest}

  defp escape([escaped | rest]) when escaped in ~c"dDsSwW" do
    kind =
      cond do
        escaped in ~c"dD" -> :digit
        escaped in ~c"sS" -> :space
        true -> :word
      end

    {{:set, kind, escaped in ~c"DSW"}, rest}
  end

  defp escape(_rest), do: invalid()

  defp build({:char, predicate}, state) do
    {start, state} = add_state(predicate, state)
    {finish, state} = add_state(nil, state)
    {{start, finish}, edge(state, start, finish)}
  end

  defp build({:sequence, nodes}, state), do: build_sequence(nodes, empty(state))

  defp build({:alternate, nodes}, state) do
    {{start, finish}, state} = empty(state, false)

    state =
      Enum.reduce(nodes, state, fn node, state ->
        {{left, right}, state} = build(node, state)
        state |> edge(start, left) |> edge(right, finish)
      end)

    {{start, finish}, state}
  end

  defp build({:repeat, node, minimum, maximum}, state) do
    {fragment, state} = repeat_required(node, minimum, empty(state))

    if maximum == :infinity do
      {child, state} = build(node, state)
      {{left, right}, state} = optional(child, state)
      state = edge(state, elem(child, 1), elem(child, 0))
      concatenate(fragment, {left, right}, state)
    else
      repeat_optional(node, maximum - minimum, {fragment, state})
    end
  end

  defp repeat_required(_node, 0, result), do: result

  defp repeat_required(node, count, {fragment, state}) do
    {child, state} = build(node, state)
    repeat_required(node, count - 1, concatenate(fragment, child, state))
  end

  defp repeat_optional(_node, 0, result), do: result

  defp repeat_optional(node, count, {fragment, state}) do
    {child, state} = build(node, state)
    {child, state} = optional(child, state)
    repeat_optional(node, count - 1, concatenate(fragment, child, state))
  end

  defp build_sequence([], result), do: result

  defp build_sequence([node | rest], {fragment, state}) do
    {child, state} = build(node, state)
    build_sequence(rest, concatenate(fragment, child, state))
  end

  defp empty(state, join? \\ true) do
    {start, state} = add_state(nil, state)
    {finish, state} = add_state(nil, state)
    {{start, finish}, if(join?, do: edge(state, start, finish), else: state)}
  end

  defp optional({left, right}, state) do
    {{start, finish}, state} = empty(state)
    {{start, finish}, state |> edge(start, left) |> edge(right, finish)}
  end

  defp concatenate({start, left}, {right, finish}, state),
    do: {{start, finish}, edge(state, left, right)}

  defp add_state(predicate, {states, count}) do
    if count == @states, do: Budget.refuse()
    {count, {Map.put(states, count, {predicate, []}), count + 1}}
  end

  defp edge({states, count}, from, to) do
    {predicate, edges} = Map.fetch!(states, from)
    {Map.put(states, from, {predicate, [to | edges]}), count}
  end

  defp invalid, do: raise(Invalid)
end
