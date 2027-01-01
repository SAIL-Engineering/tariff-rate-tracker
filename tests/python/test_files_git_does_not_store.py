"""On GitHub a test is skipped only for a file .gitignore keeps out of the repository. Any other failure still fails."""
import subprocess

from conftest import ROOT, file_git_does_not_store

ABSENT = "data/us_notes/chapter99_1900_rev_1.pdf"


def opening(path):
    return FileNotFoundError(2, "No such file or directory", str(path))


def test_an_ignored_official_file_is_named():
    assert file_git_does_not_store(opening(ROOT / ABSENT)) == ABSENT
    assert file_git_does_not_store(opening(ABSENT)) == ABSENT
    read = subprocess.CalledProcessError(1, ["pdftotext", "-layout", str(ROOT / ABSENT), "-"])
    assert file_git_does_not_store(read) == ABSENT


def test_a_wrapped_error_is_followed_to_its_cause():
    wrapped = ValueError("unreadable")
    wrapped.__cause__ = opening(ROOT / ABSENT)
    assert file_git_does_not_store(wrapped) == ABSENT


def test_everything_else_still_fails(tmp_path):
    assert file_git_does_not_store(AssertionError("wrong rate")) is None
    assert file_git_does_not_store(opening("pdftotext")) is None                        # a missing program
    assert file_git_does_not_store(opening(tmp_path / "x.pdf")) is None                 # a test's own file
    assert file_git_does_not_store(opening(ROOT / "config/no_such_file.yaml")) is None  # outside data/
    assert file_git_does_not_store(opening(ROOT / "data/no_such_file.yaml")) is None    # not ignored: it should be here
