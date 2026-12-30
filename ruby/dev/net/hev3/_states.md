# HEv3条件判定 (仮)

```ruby
loop do

  # --- 接続試行 ---

  if Resolution Delay中ではない
     かつ Connection Attempt Delay中ではない
     かつ 選択可能な接続候補が存在する

    if PREF64を取得済み
       かつ NAT64再試行候補が存在する
      NAT64再試行候補を選択する
      IPv4アドレスからIPv6アドレスを合成する
    else
      優先順位に従って未選択の接続候補を選択する
      選択済みとして記録する
    end

    TCP接続試行を開始する

    if TCP接続が即座に成功した
       かつ TLSを使用しない
      接続成功として終了する
    end

    if TCP接続が即座に成功した
       かつ TLSを使用する
      TLSハンドシェイクを開始する

      if TLSハンドシェイクが即座に成功した
        接続成功として終了する
      end

      if TLSハンドシェイクに失敗した
        ソケットを閉じる
        エラーを記録する
        次のループへ進む
      end

      TLSハンドシェイク中のソケットとして登録する
      Connection Attempt Delayを設定する
    end

    if TCP接続試行が待機状態になった
      TCP接続試行中のソケットとして登録する
      Connection Attempt Delayを設定する
    end

    if TCP接続試行が即座に失敗した
      ソケットを閉じる
      エラーを記録する

      if IPv4への接続試行である
         かつ ENETUNREACHが発生した
         かつ PREF64を探索中もしくは取得済み
         かつ NAT64合成対象のアドレスである

        NAT64再試行候補に追加する
      end

      if 選択可能な接続候補が存在する

        待機せず次の接続試行へ進む
      end
    end
  end

  # --- 待機時間の決定 ---

  if 選択可能な接続候補が存在する
    if Resolution Delay中である
      Resolution Delayの満了時刻を待機期限とする
    elsif Connection Attempt Delay中である
      Connection Attempt Delayの満了時刻を待機期限とする
    end
  else
    待機期限を設けない
  end

  # --- 待機の必要性を判定 ---

  if TCP接続試行中ではない
     かつ TLSハンドシェイク中ではない
     かつ 通常の名前解決結果を待つ必要がない
     かつ PREF64の探索結果を待つ必要がない

    if 選択可能な接続候補が存在する
       かつ Resolution Delay中ではない
       かつ Connection Attempt Delay中ではない

      待機せず次の接続試行へ進む

    elsif 選択可能な接続候補が存在しない

      接続失敗として終了する
    end
  end

  # --- 待機 ---

  if 名前解決結果の通知用IOが有効である
    名前解決結果の通知を待機対象とする
  end

  if TCP接続試行中である
    TCPソケットの書き込み可能状態を待機対象とする
  end

  if TLSハンドシェイク中である
    読み込み待ちのTLSソケットの読み込み可能状態を待機対象とする
    書き込み待ちのTLSソケットの書き込み可能状態を待機対象とする
  end

  IOの状態変化もしくは待機期限の到来まで待機する

  # --- 経過時間の反映 ---

  現在時刻を更新する

  if Resolution Delayが満了した
    Resolution Delayを解除する
  end

  if Connection Attempt Delayが満了した
    Connection Attempt Delayを解除する
  end

  # --- TCP接続確認 ---

  if 書き込み可能になったTCPソケットが存在する

    書き込み可能なTCPソケットごとに do
      TCP接続結果を確認する
      TCP接続試行中のソケットから除外する

      if TCP接続に成功した
        if TLSを使用しない
          接続成功を確定する
          TCP接続結果の確認を終了する
        elsif TLSを使用する
          TLSハンドシェイクを開始する

          if TLSハンドシェイクが即座に成功した
            接続成功を確定する
            TCP接続結果の確認を終了する
          elsif TLSハンドシェイクが待機状態になった
            TLSハンドシェイク中のソケットとして登録する
          elsif TLSハンドシェイクに失敗した
            ソケットを閉じる
            エラーを記録する
            Connection Attempt Delayを解除する
          end
        end
      elsif TCP接続に失敗した
        ソケットを閉じる
        エラーを記録する

        if 他にTCP接続試行中のソケットが存在する
           もしくは TLSハンドシェイク中のソケットが存在する
          他の接続結果の確認に進む
        elsif 選択可能な接続候補が存在する
              もしくは 未処理の問い合わせが存在する
          Connection Attempt Delayを解除する
        else
          接続失敗として終了する
        end
      end
    end
  end

  # --- TLSハンドシェイクの進行確認 ---

  if TLS接続が成功していない
     かつ 読み込み可能もしくは書き込み可能になったTLSソケットが存在する

    読み書き可能なTLSソケットごとに do

      TLSハンドシェイクを進める

      if TLSハンドシェイクに成功した
        接続成功を確定する
        TLSハンドシェイクの進行処理を終了する
      elsif TLSハンドシェイクが読み込み待ちになった
        次回の待機方向を読み込みにする
      elsif TLSハンドシェイクが書き込み待ちになった
        次回の待機方向を書き込みにする
      elsif TLSハンドシェイクに失敗した
        ソケットを閉じる
        エラーを記録する
        Connection Attempt Delayを解除する
      end
    end
  end

  if エラーが発生している
     かつ 接続に成功していない
     かつ TCP接続試行中ではない
     かつ TLSハンドシェイク中ではない
     かつ 選択可能な接続候補が存在しない
     かつ 未処理の問い合わせが存在しない

    接続失敗として終了する
  end

  # --- 名前解決結果の収集 ---

  if 名前解決結果の通知用IOが読み込み可能になった

    while 名前解決結果を取り出せる
      名前解決結果を1つ取り出す

      if 想定外のエラーが発生した
        エラー終了する
      end

      case 名前解決結果の種別
      when PREF64
        if PREF64の取得に成功した
          PREF64を適用する

          if NAT64再試行候補が存在する
            合成先IPv6アドレスを既に選択済みの再試行候補を除外する
          end

          if Aレコードの問い合わせが有効になっていない
            Aレコードの問い合わせを有効にする
          end

        else
          NAT64再試行候補を破棄する
        end

        PREF64探索完了として記録する

      when HTTPS
        if 名前解決に失敗した
          エラーを記録する
        end

        if AliasModeレコードが存在する
          AliasModeレコードを1つ選択する
          リダイレクト回数を増やす
        else
          利用可能なServiceModeレコードを抽出する
        end

        if AliasModeのリダイレクトを経験している
           かつ HTTPSの名前解決に成功した
           かつ 今回の応答にAliasModeレコードが存在しない

          AliasModeのフォールバック先を決定する
        end

      when AAAA, A
        if 名前解決に成功した
          対象ホストの名前解決結果を保存する
        else
          エラーを記録する
        end
      end

      # --- 接続Planの追加・削除 ---

      if 利用可能なServiceModeレコードが存在する
        ServiceModeレコードごとに do

          if 対象ホストがオリジンではない
             かつ 対象ホストがAliasModeのフォールバック先ではない
             かつ 対応するフォールバックPlanが存在する

            フォールバックPlanを削除する
          end

          if 対応するServiceModeのPlanが存在しない
            ServiceModeのPlanを追加する
          end
        end
      end

      if オリジンのAもしくはAAAAの名前解決結果が存在する
         かつ オリジンのフォールバックPlanが存在しない
        オリジンのフォールバックPlanを追加する
      end

      if AもしくはAAAAの名前解決結果が存在する
         かつ 対象ホストの接続Planが存在しない
        フォールバックPlanを追加する
      end

      if AliasModeのフォールバック先が存在する
         かつ リダイレクト先のHTTPS応答が空ではない
         かつ 対応するフォールバックPlanが存在しない
        AliasModeのフォールバックPlanを追加する
      end

      # --- アドレスヒントの管理 ---

      対象の接続Planごとに do

        if 対象ホストのAAAAレコードの名前解決結果を取得済み

          IPv6アドレスヒントを削除する
        end

        if 対象ホストのAレコードの名前解決結果を取得済み

          IPv4アドレスヒントを削除する
        end
      end

      # --- 追加の名前解決 ---

      if 未処理のAliasModeレコードが存在する
         かつ リダイレクト回数が上限以内である
        AliasModeのTargetNameに対するHTTPS問い合わせを開始する
      end

      名前解決対象のホストごとに do

        if AAAAレコードの問い合わせが有効である
           かつ 対象ホストのAAAAレコードを未問い合わせ

          AAAAレコードの問い合わせを開始する
        end

        if Aレコードの問い合わせが有効である
           かつ 対象ホストのAレコードを未問い合わせ

          Aレコードの問い合わせを開始する
        end
      end

      # --- 名前解決進捗の更新 ---

      if HTTPS問い合わせが完了した
         かつ 追加のAliasModeの追跡が不要である
        HTTPSを解決済みとする
      end

      if AAAAレコードの問い合わせが完了した
         もしくは 利用可能なIPv6アドレスヒントが存在する
        AAAAを解決済みとする
      end

      if Aレコードの問い合わせが完了した
         もしくは 利用可能なIPv4アドレスヒントが存在する
        Aを解決済みとする
      end
    end

    # --- 名前解決完了の確認 ---

    if 未処理の問い合わせが存在しない
      名前解決結果の通知用IOを閉じる
    end

    # --- Resolution Delayの設定・解除 ---

    if 選択可能な接続候補が存在する
      if HTTPSが解決済み
         かつ 優先アドレスファミリが解決済み
        Resolution Delayを解除する
      elsif 選択可能な接続候補が存在する
        かつ HTTPSもしくは優先アドレスファミリが未解決
        かつ Resolution Delay中ではない
        かつ 初回接続試行を開始していない

        Resolution Delayを設定する
      end
    end
  end

  # --- 接続成功の確認 ---

  if 接続に成功している
    接続成功として終了する
  end
end
```
