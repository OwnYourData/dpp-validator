require_relative "test_helper"

# CriteriaRepository#checked_against: CHECKED_AGAINST.json of the checkout or,
# in a git checkout, the output of its scripts/checked_against.rb.
class CheckedAgainstTest < ValidatorTestCase
  test "reads CHECKED_AGAINST.json of the checkout" do
    skip "no dpp-criteria checkout at #{CriteriaDir::SOURCE}" unless CriteriaDir.available?
    CriteriaDir.with({}) do |dir|
      File.write(File.join(dir, "CHECKED_AGAINST.json"), JSON.generate("criteria" => { "commit" => "a" * 40 }))
      assert_equal "a" * 40, DppValidator::CriteriaRepository.new(dir).checked_against.dig("criteria", "commit")
    end
  end

  test "without the file and the script there is nothing" do
    skip "no dpp-criteria checkout at #{CriteriaDir::SOURCE}" unless CriteriaDir.available?
    CriteriaDir.with({}) { |dir| assert_nil DppValidator::CriteriaRepository.new(dir).checked_against }
  end

  test "the checkout of the image has CHECKED_AGAINST.json with the commit of the checkout" do
    file = File.join(CriteriaDir::SOURCE, "CHECKED_AGAINST.json")
    skip "no CHECKED_AGAINST.json in #{CriteriaDir::SOURCE}" unless File.file?(file)
    repository = DppValidator::CriteriaRepository.new(CriteriaDir::SOURCE)
    assert_equal repository.commit, repository.checked_against.dig("criteria", "commit")
    assert(repository.checked_against["artifacts"].any? { |a| a["id"] == "eu-dpp-2.0.0" })
  end
end
