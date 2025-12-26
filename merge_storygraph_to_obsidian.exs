#!/usr/bin/env elixir
# merge_storygraph_to_obsidian.exs
#
# Reads StoryGraph CSV export, merges into existing Obsidian note(s),
# and writes updated + newly created notes into the current working directory.
#
# Hardcoded (as requested):
# - Existing note file path for now (Parkinson’s Law…)
# - You can change @existing_note_path or add more paths.

Mix.install([
  {:nimble_csv, "~> 1.2"}
])

defmodule StoryGraphObsidianMerge do
  alias NimbleCSV.RFC4180, as: CSV

  @existing_note_path "/Users/alex/Library/Mobile Documents/iCloud~md~obsidian/Documents/Notes/Book notes/"
  @expected_headers [
    "Title",
    "Authors",
    "Contributors",
    "ISBN/UID",
    "Format",
    "Read Status",
    "Date Added",
    "Last Date Read",
    "Dates Read",
    "Read Count",
    "Moods",
    "Pace",
    "Character- or Plot-Driven?",
    "Strong Character Development?",
    "Loveable Characters?",
    "Diverse Characters?",
    "Flawed Characters?",
    "Star Rating",
    "Review",
    "Content Warnings",
    "Content Warning Description",
    "Tags",
    "Owned?"
  ]

  # ----- Public entrypoint -----

  def run(csv_path \\ "export.csv") do
    rows =
      csv_path
      |> read_csv()
      |> Enum.sort_by(fn row ->
        row
        |> fetch_field!("Title")
        |> normalize_title()
      end)

    total_rows = length(rows)
    IO.puts("Read #{total_rows} rows from #{csv_path}")
    IO.inspect(rows)

    note_files = note_paths(@existing_note_path)
    IO.puts("Discovered #{length(note_files)} note files under #{@existing_note_path}")

    existing_notes =
      note_files
      |> Enum.flat_map(&load_existing_note/1)

    File.mkdir_p!("notes")

    {matched_paths, csv_norms} =
      Enum.with_index(rows, 1)
      |> Enum.reduce({MapSet.new(), MapSet.new()}, fn {row, idx}, {matched, norms} ->
        try do
          title =
            row
            |> fetch_field!("Title")
            |> to_s()

          isbn_field =
            row
            |> fetch_field!("ISBN/UID")
            |> to_s()
            |> String.trim()

          title_for_files =
            title
            |> ensure_title(idx, isbn_field)
            |> strip_trailing_parenthetical()

          norm = normalize_csv_title(title)
          IO.puts("[#{idx}/#{total_rows}] #{title} (norm: #{norm})")
          isbn = isbn_field
          norms = MapSet.put(norms, norm)

          authors =
            row
            |> fetch_field!("Authors")
            |> parse_authors()

          tags_raw =
            row
            |> fetch_field!("Tags")
            |> parse_tags()

          owned? =
            row
            |> fetch_field!("Owned?")
            |> to_s()
            |> String.trim()
            |> String.downcase() == "yes"

          read_status =
            row
            |> fetch_field!("Read Status")
            |> to_s()
            |> String.trim()
            |> String.downcase()

          years =
            row
            |> fetch_field!("Dates Read")
            |> parse_years()

          ownership = ownership_value(owned?, tags_raw)
          status = status_value(read_status)

          review =
            row
            |> fetch_field!("Review")
            |> normalize_review()

          tag_paths =
            tags_raw
            |> build_tag_paths(read_status)

          case find_matching_note(existing_notes, norm) do
            nil ->
              created =
                create_new_note(
                  %{
                    "authors" => authors,
                    "isbn" => isbn,
                    "ownership" => ownership,
                    "read" => years,
                    "status" => status
                  },
                  review,
                  tag_paths
                )

              base_name = build_new_note_basename(title_for_files, authors)
              out_name = unique_filename("notes/" <> base_name <> ".md")
              File.write!(out_name, created)
              IO.puts("[#{idx}/#{total_rows}] Created #{out_name}")
              {matched, norms}

            existing ->
              updated =
                update_existing_note(
                  existing.content,
                  %{
                    "authors" => authors,
                    "isbn" => isbn,
                    "ownership" => ownership,
                    "read" => years,
                    "status" => status
                  },
                  review,
                  tag_paths
                )

              out_name = "notes/" <> existing.basename
              File.write!(out_name, updated)
              IO.puts("[#{idx}/#{total_rows}] Updated #{out_name}")
              {MapSet.put(matched, existing.path), norms}
          end
        rescue
          e ->
            IO.puts(
              "[#{idx}/#{total_rows}] Error while processing #{row["Title"] |> to_s()}: #{Exception.message(e)}"
            )

            reraise e, __STACKTRACE__
        end
      end)

    unmatched = unmatched_notes(existing_notes, matched_paths)

    if unmatched == [] do
      IO.puts("\nAll existing notes matched a CSV entry.")
    else
      IO.puts("\nExisting notes without CSV matches:")

      csv_norm_list =
        csv_norms
        |> MapSet.to_list()
        |> Enum.sort()

      unmatched
      |> Enum.with_index(1)
      |> Enum.each(fn {note, idx} ->
        IO.puts("#{idx}. #{note.title} (note norm: #{note.norm_title})")
      end)

      # IO.puts("\nNormalised CSV titles:")
      # IO.puts(Enum.join(csv_norm_list, "\n"))
    end
  end

  # ----- CSV -----

  defp read_csv(csv_path) do
    csv = File.read!(csv_path)

    case CSV.parse_string(csv) do
      [] ->
        []

      [header | data] ->
        {header_keys, rows} = normalize_headers(header, data)

        Enum.map(rows, fn row ->
          header_keys
          |> Enum.with_index()
          |> Enum.reduce(%{}, fn {key, idx}, acc ->
            Map.put(acc, key, Enum.at(row, idx) || "")
          end)
        end)
    end
  end

  # ----- Existing note loading -----

  defp note_paths(path) do
    cond do
      File.dir?(path) -> Path.wildcard(Path.join(path, "**/*.md"))
      File.regular?(path) -> [path]
      true -> []
    end
  end

  defp load_existing_note(path) do
    if File.exists?(path) do
      basename = Path.basename(path)
      base = Path.rootname(basename)
      content = File.read!(path)

      [
        %{
          path: path,
          basename: basename,
          title: base,
          norm_title: normalize_title(base),
          content: content
        }
      ]
    else
      []
    end
  end

  # ----- Note merge/create -----

  defp update_existing_note(note_text, props, review, tag_paths) do
    {fm_text, body_text} = split_frontmatter(note_text)
    {fm_map, order} = parse_frontmatter(fm_text)

    {fm_map2, order2} = merge_frontmatter(fm_map, order, props)

    {body_without_tags, existing_tags} = split_body_and_tags(body_text)

    merged_tags =
      (existing_tags ++ Enum.map(tag_paths, &("#" <> &1)))
      |> dedupe_preserve_order()

    body2 =
      body_without_tags
      |> String.trim_trailing()
      |> maybe_append_review(review, body_without_tags)
      |> append_tags_block(merged_tags)

    frontmatter = emit_frontmatter(fm_map2, order2)

    frontmatter <> "\n\n" <> body2
  end

  defp create_new_note(props, review, tag_paths) do
    {fm_map, order} = build_frontmatter_from_props(props)

    tag_paths = ensure_new_note_tags(tag_paths)

    tags =
      tag_paths
      |> Enum.map(&("#" <> &1))
      |> dedupe_preserve_order()

    body =
      ""
      |> maybe_append_review(review)
      |> append_tags_block(tags)

    emit_frontmatter(fm_map, order) <> "\n\n" <> body
  end

  # ----- Frontmatter parsing/emitting -----

  defp split_frontmatter(text) do
    lines = String.split(text, ~r/\R/, trim: false)

    case lines do
      ["---" | rest] ->
        {fm_lines, after_lines} = take_until_marker(rest, [])
        fm_text = Enum.join(fm_lines, "\n")
        body_text = Enum.join(after_lines, "\n")
        {fm_text, body_text}

      _ ->
        {"", text}
    end
  end

  defp take_until_marker([], acc), do: {Enum.reverse(acc), []}

  defp take_until_marker(["---" | tail], acc), do: {Enum.reverse(acc), tail}

  defp take_until_marker([h | t], acc), do: take_until_marker(t, [h | acc])

  defp parse_frontmatter(fm_text) do
    lines = String.split(fm_text, ~r/\R/, trim: false)

    {map, order, current_list_key} =
      Enum.reduce(lines, {%{}, [], nil}, fn line, {m, ord, cur} ->
        cond do
          Regex.match?(~r/^\s*$/, line) ->
            {m, ord, cur}

          m1 = Regex.run(~r/^([A-Za-z0-9_-]+):\s*(.*)\s*$/, line) ->
            [_, key, rest] = m1

            cond do
              rest == "" ->
                m2 = Map.put_new(m, key, [])
                ord2 = if key in ord, do: ord, else: ord ++ [key]
                {m2, ord2, key}

              true ->
                val = parse_scalar(rest)
                ord2 = if key in ord, do: ord, else: ord ++ [key]
                {Map.put(m, key, val), ord2, nil}
            end

          m2 = Regex.run(~r/^\s*-\s*(.*)\s*$/, line) ->
            [_, item] = m2

            if is_binary(cur) do
              list = Map.get(m, cur, [])
              {Map.put(m, cur, list ++ [parse_scalar(item)]), ord, cur}
            else
              {m, ord, cur}
            end

          true ->
            {m, ord, cur}
        end
      end)

    {map, order}
  end

  defp parse_scalar(s) do
    s = String.trim(s)

    cond do
      Regex.match?(~r/^\d+$/, s) -> String.to_integer(s)
      String.downcase(s) == "true" -> true
      String.downcase(s) == "false" -> false
      s == "[]" -> []
      true -> unquote_yamlish(s)
    end
  end

  defp unquote_yamlish(s) do
    s = String.trim(s)

    cond do
      String.starts_with?(s, "\"") and String.ends_with?(s, "\"") and byte_size(s) >= 2 ->
        inner = s |> String.slice(1, byte_size(s) - 2)
        inner |> String.replace("\\\"", "\"") |> String.replace("\\\\", "\\")

      String.starts_with?(s, "'") and String.ends_with?(s, "'") and byte_size(s) >= 2 ->
        s |> String.slice(1, byte_size(s) - 2)

      true ->
        s
    end
  end

  defp merge_frontmatter(fm_map, order, props) do
    {fm_map2, order2} =
      Enum.reduce(props, {fm_map, order}, fn
        {"authors", list}, {m, ord} ->
          if is_list(list) and length(list) > 0 do
            ord2 = ensure_key_order(ord, "authors")
            {Map.put(m, "authors", list), ord2}
          else
            {m, ord}
          end

        {"isbn", val}, {m, ord} ->
          if is_binary(val) and String.trim(val) != "" do
            ord2 = ensure_key_order(ord, "isbn")
            {Map.put(m, "isbn", val), ord2}
          else
            {m, ord}
          end

        {"ownership", val}, {m, ord} ->
          ord2 = ensure_key_order(ord, "ownership")
          {Map.put(m, "ownership", val), ord2}

        {"status", val}, {m, ord} ->
          if is_binary(val) and String.trim(val) != "" do
            ord2 = ensure_key_order(ord, "status")
            {Map.put(m, "status", val), ord2}
          else
            {m, ord}
          end

        {"read", years}, {m, ord} ->
          if is_list(years) and length(years) > 0 do
            ord2 = ensure_key_order(ord, "read")
            {Map.put(m, "read", years), ord2}
          else
            {m, ord}
          end

        _, acc ->
          acc
      end)

    {fm_map2, order2}
  end

  defp ensure_key_order(order, key) do
    if key in order, do: order, else: order ++ [key]
  end

  defp emit_frontmatter(fm_map, order) do
    keys =
      cond do
        order == [] -> fm_map |> Map.keys() |> Enum.sort()
        true -> order ++ (fm_map |> Map.keys() |> Enum.reject(&(&1 in order)))
      end

    body =
      keys
      |> Enum.map(fn k ->
        v = Map.get(fm_map, k)

        cond do
          is_list(v) ->
            items =
              v
              |> Enum.map(fn item -> "  - " <> yaml_scalar(item) end)
              |> Enum.join("\n")

            "#{k}:\n#{items}"

          true ->
            "#{k}: #{yaml_scalar(v)}"
        end
      end)
      |> Enum.join("\n")

    "---\n" <> body <> "\n---"
  end

  defp yaml_scalar(v) when is_integer(v), do: Integer.to_string(v)
  defp yaml_scalar(v) when is_boolean(v), do: if(v, do: "true", else: "false")

  defp yaml_scalar(v) when is_binary(v) do
    s = String.trim(v)

    needs_quotes? =
      s == "" or
        String.contains?(s, ["\n", ":", "#", "{", "}", "[", "]"]) or
        String.starts_with?(s, ["-", "?", "!", "*", "&"]) or
        Regex.match?(~r/^\s|\s$/, v)

    if needs_quotes? do
      "\"" <>
        (s
         |> String.replace("\\", "\\\\")
         |> String.replace("\"", "\\\"")) <> "\""
    else
      s
    end
  end

  defp yaml_scalar(v) when is_list(v), do: "[]"
  defp yaml_scalar(v), do: yaml_scalar(to_string(v))

  defp build_frontmatter_from_props(props) do
    fm =
      %{}
      |> maybe_put("authors", props["authors"], &is_list_nonempty/1)
      |> maybe_put("isbn", props["isbn"], &is_nonempty_string/1)
      |> Map.put("ownership", props["ownership"])
      |> maybe_put("status", props["status"], &is_nonempty_string/1)
      |> maybe_put("read", props["read"], &is_list_nonempty/1)

    order =
      ["authors", "isbn", "ownership", "status", "read"]
      |> Enum.filter(&Map.has_key?(fm, &1))

    {fm, order}
  end

  defp maybe_put(map, key, val, pred) do
    if pred.(val), do: Map.put(map, key, val), else: map
  end

  defp is_nonempty_string(v), do: is_binary(v) and String.trim(v) != ""
  defp is_list_nonempty(v), do: is_list(v) and length(v) > 0

  # ----- Body + tags -----

  defp split_body_and_tags(body) do
    lines = String.split(body, ~r/\R/, trim: false)

    # drop trailing blank lines
    lines = drop_trailing_blanks(lines)

    {tag_lines_rev, rest_rev} =
      lines
      |> Enum.reverse()
      |> Enum.split_while(fn line ->
        t = String.trim(line)
        t != "" and String.starts_with?(t, "#books/")
      end)

    tag_lines = Enum.reverse(tag_lines_rev)
    rest_lines = Enum.reverse(rest_rev)

    existing_tags =
      tag_lines
      |> Enum.flat_map(fn line ->
        line
        |> String.split(~r/\s+/, trim: true)
        |> Enum.filter(&String.starts_with?(&1, "#"))
      end)

    {Enum.join(rest_lines, "\n"), existing_tags}
  end

  defp drop_trailing_blanks(lines) do
    lines
    |> Enum.reverse()
    |> Enum.drop_while(&(String.trim(&1) == ""))
    |> Enum.reverse()
  end

  defp maybe_append_review(body, review, existing_body \\ nil) do
    review = to_s(review)

    cond do
      review == "" ->
        body

      existing_body && duplicate_review?(review, existing_body) ->
        body

      true ->
        body =
          if String.trim(body) == "" do
            ""
          else
            String.trim_trailing(body) <> "\n\n"
          end

        (body <> review) |> String.trim_trailing()
    end
  end

  defp append_tags_block(body, tags) do
    tags_text =
      tags
      |> dedupe_preserve_order()
      |> Enum.join("\n")

    cond do
      tags_text == "" ->
        body <> "\n"

      String.trim(body) == "" ->
        tags_text <> "\n"

      true ->
        String.trim_trailing(body) <> "\n\n" <> tags_text <> "\n"
    end
  end

  defp dedupe_preserve_order(list) do
    {out, _seen} =
      Enum.reduce(list, {[], MapSet.new()}, fn item, {acc, seen} ->
        if MapSet.member?(seen, item) do
          {acc, seen}
        else
          {acc ++ [item], MapSet.put(seen, item)}
        end
      end)

    out
  end

  # ----- Transformations -----

  defp duplicate_review?(review, existing_body) do
    review_norm = normalize_for_compare(review)
    body_norm = normalize_for_compare(existing_body)

    review_norm != "" and body_norm != "" and String.bag_distance(review_norm, body_norm) > 0.9
  end

  defp normalize_for_compare(text) do
    text
    |> to_s()
    |> String.downcase()
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
  end

  defp ensure_new_note_tags(tag_paths) do
    cleaned = dedupe_preserve_order(tag_paths)
    if cleaned == [], do: ["books/fiction"], else: cleaned
  end

  defp ownership_value(false, _tags), do: "none"

  defp ownership_value(true, tags) do
    if Enum.any?(tags, &(&1 == "paper")), do: "paper", else: "ebook"
  end

  defp status_value(read_status) do
    case String.downcase(to_s(read_status)) do
      "did-not-finish" -> "abandoned"
      "unread" -> "unread"
      _ -> "finished"
    end
  end

  defp parse_authors(nil), do: []
  defp parse_authors(""), do: []

  defp parse_authors(s) do
    s
    |> to_s()
    |> String.trim()
    |> split_authors()
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp split_authors(s) do
    # StoryGraph typically uses comma separation for multiple authors.
    # This will also split on " & " or " and " if present.
    Regex.split(~r/\s*(?:,|;|&|\sand\s)\s*/u, s, trim: true)
  end

  defp normalize_review(s) do
    s
    |> to_s()
    |> String.replace(~r/<br\s*\/?>/iu, "\n")
    |> String.trim()
  end

  defp parse_tags(nil), do: []
  defp parse_tags(""), do: []

  defp parse_tags(s) do
    s
    |> to_s()
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.map(&String.downcase/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp build_tag_paths(tags_raw, _read_status) do
    tags_raw
    |> Enum.reject(&(&1 == "paper"))
    |> Enum.flat_map(&map_tag/1)
    |> dedupe_preserve_order()
  end

  defp map_tag("non-fiction"), do: ["books/non-fiction"]
  defp map_tag("sci-fi"), do: ["books/fiction/sci-fi"]
  defp map_tag("favourites"), do: ["books/favourites"]
  defp map_tag("india"), do: ["books/india"]
  defp map_tag("paper"), do: []
  defp map_tag(other), do: ["books/non-fiction/" <> slug(other)]

  defp slug(s) do
    s
    |> String.downcase()
    |> String.trim()
    |> String.replace(~r/\s+/u, "-")
    |> String.replace(~r/[^a-z0-9\-_]/u, "")
  end

  defp parse_years(nil), do: []
  defp parse_years(""), do: []

  defp parse_years(s) do
    Regex.scan(~r/\b(19\d{2}|20\d{2})\b/u, to_s(s))
    |> Enum.map(fn [_, y] -> String.to_integer(y) end)
    |> Enum.uniq()
    |> Enum.sort(:desc)
  end

  defp fetch_field!(row, key) do
    norm_key = normalize_key(key)

    case Map.get(row, norm_key) do
      nil ->
        available = row |> Map.keys() |> Enum.join(", ")
        raise "Missing CSV column #{inspect(key)}. Available columns: #{available}"

      val ->
        val
    end
  end

  defp ensure_title(title, idx, isbn) do
    clean = title |> to_s() |> String.trim()

    cond do
      clean != "" -> clean
      is_binary(isbn) and String.trim(isbn) != "" -> "untitled-#{String.trim(isbn)}"
      true -> "untitled-#{idx}"
    end
  end

  defp normalize_headers(header, data) do
    cleaned = Enum.map(header, &normalize_key/1)

    if "title" in cleaned do
      {cleaned, data}
    else
      expected = Enum.map(@expected_headers, &normalize_key/1)
      {expected, [header | data]}
    end
  end

  defp normalize_key(key) do
    key
    |> to_s()
    |> String.replace("\uFEFF", "")
    |> String.replace("\u00A0", " ")
    |> String.trim()
    |> String.downcase()
  end

  defp normalize_csv_title(s) do
    s
    |> to_s()
    |> String.replace("’", "'")
    |> String.replace(":", "-")
    |> String.downcase()
    |> String.trim()
  end

  defp normalize_title(s) do
    s
    |> to_s()
    |> strip_trailing_parenthetical()
    |> String.replace("’", "'")
    |> String.replace(":", "-")
    |> String.downcase()
    |> String.trim()
  end

  defp strip_trailing_parenthetical(s) do
    s
    |> to_s()
    |> String.replace(~r/\s*\([^)]*\)\s*$/u, "")
    |> String.trim()
  end

  defp find_matching_note(existing_notes, csv_norm_title) do
    csv_norm_title = to_s(csv_norm_title)

    Enum.find(existing_notes, fn note ->
      note_norm = note.norm_title

      note_norm != "" and
        (csv_norm_title == note_norm or String.starts_with?(csv_norm_title, note_norm <> "-"))
    end)
  end

  defp unmatched_notes(notes, matched_paths) do
    Enum.reject(notes, fn note -> MapSet.member?(matched_paths, note.path) end)
  end

  defp build_new_note_basename(title_for_files, authors) do
    first_author =
      authors
      |> List.first()
      |> to_s()
      |> String.trim()

    title =
      if first_author == "" do
        title_for_files
      else
        "#{title_for_files} (#{first_author})"
      end

    safe_filename(title)
  end

  defp safe_filename(s) do
    s
    |> to_s()
    |> String.trim()
    |> String.replace(~r/[\/\\:\*\?"<>\|]/u, "-")
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
  end

  defp unique_filename(name) do
    if File.exists?(name) do
      base = Path.rootname(name)
      ext = Path.extname(name)

      1
      |> Stream.iterate(&(&1 + 1))
      |> Enum.find_value(fn n ->
        candidate = "#{base} (#{n})#{ext}"
        if File.exists?(candidate), do: nil, else: candidate
      end)
    else
      name
    end
  end

  defp to_s(nil), do: ""
  defp to_s(v) when is_binary(v), do: v
  defp to_s(v), do: to_string(v)
end

StoryGraphObsidianMerge.run()
