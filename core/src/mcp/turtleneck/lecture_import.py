"""Download one TLS lecture without changing playback or attendance state.

The normal lecture-audio command intentionally serves only watched lectures.
This entry point is for a user who explicitly imports a lecture video from the
Lapal TLS panel. It repeats the provider's enrollment, activity, notice and
download-protection checks, then downloads only the observed media URL.
"""

from contextlib import closing, redirect_stdout
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from html import unescape
from urllib.parse import urlsplit

ROOT = Path(os.environ.get("LAPAL_TURTLENECK", Path.cwd())).resolve()
sys.path.insert(0, str(ROOT))

from features.lecture_audio import ffmpeg_path
from providers.credentials import load_active_alias, profile_db_path, site_key
from providers.lecture_media import download_media, media_plan
from providers.moodle_provider import (
    MoodleTLSProvider,
    _ActivityParser,
    _download_restriction,
    _plain_text,
)
from providers.moodle_session import DownloadRestricted, LoginError, RequestBackoff
from scripts.sync_tls import _login_with_retries
from storage.local_db import LocalDatabase


class ImportFailure(RuntimeError):
    pass


def _source_plan(session, user_id, lecture, *, video):
    identifier = str(lecture.get("externalId", ""))
    if (
        lecture.get("source") != "tls"
        or not re.fullmatch(r"[1-9][0-9]*", identifier)
        or lecture.get("id") != "tls-lecture-" + identifier
    ):
        raise ImportFailure("선택한 강의를 확인하지 못했어요.")

    provider = MoodleTLSProvider(session)
    course = next(
        (item for item in provider.get_courses(user_id) if item["id"] == lecture["courseId"]),
        None,
    )
    if course is None:
        raise ImportFailure("현재 수강 중인 과목의 강의가 아니에요.")

    parser = _ActivityParser()
    parser.feed(provider._course_page(course))
    pattern = re.compile(r"/mod/vod/view\.php\?id=" + re.escape(identifier) + r"(?:&|$)")
    activity = next((item for item in parser.items if pattern.search(item["href"])), None)
    title = next((name for href, name in provider._course_activity_links(course) if pattern.search(href)), None)
    if activity is None or title != lecture["title"]:
        raise ImportFailure("강의 정보가 바뀌었어요. TLS 목록을 새로 받아 주세요.")

    provider._courses = [course]
    notices = provider.get_notices(user_id)
    if _download_restriction(activity["text"], lecture["title"], notices, videos=True):
        raise DownloadRestricted("이 강의는 다운로드가 제한되어 있어요.")

    viewer, final = session.get_page(
        "/mod/vod/viewer.php?id=" + identifier,
        allowed_origin=urlsplit(session.base_url).hostname,
    )
    if "/login" in urlsplit(final).path:
        raise LoginError("학교 연결이 만료됐어요. 다시 연결해 주세요.")
    if _download_restriction(_plain_text(viewer), lecture["title"], [], videos=True):
        raise DownloadRestricted("이 강의는 다운로드가 제한되어 있어요.")
    if re.search(
        r"\b(?:allow_?download|file_download)\s*[:=]\s*[\"']?(?:0|false)\b|\bdrm\s*:",
        viewer,
        re.I,
    ):
        raise DownloadRestricted("보호되거나 저장이 제한된 영상이에요.")

    candidates = []
    for block in re.findall(r"\bsources\s*[:=]\s*\[(.*?)\]", viewer, re.S):
        candidates.extend(
            re.findall(r"[\"']?(?:file|src|url)[\"']?\s*:\s*([\"'])(.*?)\1", block, re.S)
        )
    candidates.extend(
        re.findall(r"<source\b[^>]*\bsrc\s*=\s*([\"'])(.*?)\1", viewer, re.I | re.S)
    )
    if not candidates:
        raise ImportFailure("TLS에서 실제 영상 주소를 찾지 못했어요.")

    for _, source in candidates[:4]:
        try:
            return media_plan(session, unescape(source).replace("\\/", "/"), video=video)
        except (DownloadRestricted, RequestBackoff):
            raise
        except ValueError:
            continue
    raise ImportFailure("TLS가 제공한 영상 형식을 읽지 못했어요.")


def _save(session, plan, *, video):
    os.environ["PATH"] = os.environ.get("PATH", "") + ":/opt/homebrew/bin:/usr/local/bin"
    try:
        encoder = ffmpeg_path()
    except RuntimeError as error:
        raise ImportFailure(str(error)) from error

    with tempfile.TemporaryDirectory(prefix="lapal-lecture-") as directory:
        folder = Path(directory)
        source = folder / "source"
        download_media(session, plan, source)
        input_format = "mov" if plan["format"] == "mp4" else plan["format"]
        suffix = ".mp4" if video else ".m4a"
        output = tempfile.NamedTemporaryFile(prefix="Lapal-lecture-", suffix=suffix, delete=False)
        output.close()
        command = [
            encoder,
            "-nostdin",
            "-v",
            "error",
            "-y",
            "-protocol_whitelist",
            "file",
            "-f",
            input_format,
            "-i",
            str(source),
        ]
        if video:
            command += ["-map", "0:v:0?", "-map", "0:a:0?", "-c:v", "copy", "-c:a", "aac"]
        else:
            command += ["-vn", "-map", "0:a:0", "-c:a", "aac"]
        command += ["-movflags", "+faststart", output.name]
        try:
            subprocess.run(command, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        except (OSError, subprocess.CalledProcessError) as error:
            Path(output.name).unlink(missing_ok=True)
            raise ImportFailure("영상의 미디어 트랙을 저장하지 못했어요.") from error
        return output.name


def _fetch(identifier, mode):
    if mode not in {"video", "audio"}:
        raise ImportFailure("지원하지 않는 저장 형식이에요.")
    base_url = os.environ.get("TLS_BASE_URL", "https://tls.kku.ac.kr")
    account = os.environ.get("TLS_ACCOUNT_ALIAS") or load_active_alias(site_key(base_url))
    database_path = profile_db_path(base_url, account)
    if not database_path.is_file():
        raise ImportFailure("먼저 학교 계정을 연결하고 TLS 목록을 가져와 주세요.")

    username, session = _login_with_retries(base_url, os.environ.get("TLS_USERNAME"), stored_only=True)
    user_id = os.environ.get("UNIVERSITY_AGENT_USER_ID", username)
    with closing(LocalDatabase(database_path, read_only=True)) as database:
        lecture = next((item for item in database.get_lectures(user_id) if item["id"] == identifier), None)
    if lecture is None:
        raise ImportFailure("현재 계정에서 강의를 찾지 못했어요.")
    plan = _source_plan(session, user_id, lecture, video=mode == "video")
    return _save(session, plan, video=mode == "video")


def main():
    try:
        with redirect_stdout(sys.stderr):
            path = _fetch(sys.argv[1], sys.argv[2])
        print(json.dumps({"localPath": path}, ensure_ascii=False))
    except DownloadRestricted as error:
        print(json.dumps({"error": str(error) or "다운로드가 제한되거나 보호된 영상이에요."}, ensure_ascii=False))
        raise SystemExit(1)
    except LoginError:
        print(json.dumps({"error": "TLS 계정을 다시 연결해 주세요."}, ensure_ascii=False))
        raise SystemExit(1)
    except RequestBackoff:
        print(json.dumps({"error": "TLS 요청이 많아요. 잠시 후 다시 시도해 주세요."}, ensure_ascii=False))
        raise SystemExit(1)
    except Exception as error:
        print(json.dumps({"error": str(error) or "강의를 가져오지 못했어요."}, ensure_ascii=False))
        raise SystemExit(1)


if __name__ == "__main__":
    main()
